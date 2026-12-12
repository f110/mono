package controllerutil

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"slices"
	"sync"
	"time"

	"go.f110.dev/kubeproto/go/apis/metav1"
	"go.f110.dev/xerrors"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/propagation"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	semconv "go.opentelemetry.io/otel/semconv/v1.40.0"
	"go.opentelemetry.io/otel/trace"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"
	typedcorev1 "k8s.io/client-go/kubernetes/typed/core/v1"
	"k8s.io/client-go/tools/cache"
	"k8s.io/client-go/tools/record"

	"go.f110.dev/mono/go/ctxutil"
	"go.f110.dev/mono/go/k8s/client"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/parallel"
)

const (
	tracerName               = "go.f110.dev/mono/go/k8s/controllers/controllerutil"
	changedAttributeKey      = attribute.Key("k8s.controller.changed")
	clientVerbKey            = attribute.Key("k8s.client.verb")
	traceparentAnnotationKey = "tracing.k8s.io/traceparent"
	traceparentHeader        = "traceparent"
)

type Controller interface {
	ObjectToKeys(obj any) []string
	GetObject(key string) (runtime.Object, error)
	UpdateObject(ctx context.Context, obj runtime.Object) (runtime.Object, error)
	Reconcile(ctx context.Context, obj runtime.Object) error
	Finalize(ctx context.Context, obj runtime.Object) error
}

type Reconciler interface {
	Reconcile(ctx context.Context, obj runtime.Object) error
	Finalize(ctx context.Context, obj runtime.Object) error
}

func containsString(v []string, s string) bool {
	return slices.Contains(v, s)
}

func traceparent(ctx context.Context) string {
	carrier := propagation.MapCarrier{}
	propagation.TraceContext{}.Inject(ctx, carrier)
	return carrier.Get(traceparentHeader)
}

type GenericReconciler[T runtime.Object] interface {
	Reconcile(ctx context.Context, obj T) error
	Finalize(ctx context.Context, obj T) error
}

type GenericControllerBase[T runtime.Object] struct {
	name          string
	tracer        trace.Tracer
	log           *slog.Logger
	recorder      record.EventRecorder
	queue         *WorkQueue
	supervisor    *parallel.Supervisor
	informers     []cache.SharedIndexInformer
	eventSource   []cache.SharedIndexInformer
	finalizers    []string
	getObjectFn   func(namespace, name string) (T, error)
	patchObjectFn func(ctx context.Context, namespace, name string, pt types.PatchType, data []byte, opts metav1.PatchOptions, subresources ...string) (T, error)
	newReconciler func() GenericReconciler[T]
}

func NewGenericControllerBase[T runtime.Object](
	name string,
	newReconciler func() GenericReconciler[T],
	k8sClient kubernetes.Interface,
	eventSource []cache.SharedIndexInformer,
	informers []cache.SharedIndexInformer,
	finalizers []string,
	getObjectFn func(namespace, name string) (T, error),
	patchObjectFn func(ctx context.Context, namespace, name string, pt types.PatchType, data []byte, opts metav1.PatchOptions, subresources ...string) (T, error),
) *GenericControllerBase[T] {
	l := logger.Log.With(slog.String("logger", name))
	eventBroadcaster := record.NewBroadcaster()
	eventBroadcaster.StartLogging(func(format string, args ...any) {
		l.Info(fmt.Sprintf(format, args...))
	})
	eventBroadcaster.StartRecordingToSink(&typedcorev1.EventSinkImpl{Interface: k8sClient.CoreV1().Events("")})
	recorder := eventBroadcaster.NewRecorder(client.Scheme, corev1.EventSource{Component: name})

	return &GenericControllerBase[T]{
		name:          name,
		tracer:        otel.Tracer(tracerName),
		log:           l,
		recorder:      recorder,
		queue:         NewWorkQueue(name),
		eventSource:   eventSource,
		informers:     informers,
		finalizers:    finalizers,
		newReconciler: newReconciler,
		getObjectFn:   getObjectFn,
		patchObjectFn: patchObjectFn,
	}
}

func (b *GenericControllerBase[T]) StartWorkers(ctx context.Context, workers int) {
	for _, v := range b.eventSource {
		v.AddEventHandler(cache.ResourceEventHandlerFuncs{
			AddFunc:    b.onAdd,
			UpdateFunc: b.onUpdate,
			DeleteFunc: b.onDelete,
		})
	}

	b.log.Info("Wait to sync all informers cache")
	if !b.WaitForSync(ctx) {
		return
	}

	b.supervisor = parallel.NewSupervisor(ctx)
	b.supervisor.Log = b.log
	for range workers {
		b.supervisor.Add(b.worker)
	}
}

func (b *GenericControllerBase[T]) Shutdown() {
	b.queue.Shutdown()

	if b.supervisor != nil {
		ctx, cancel := ctxutil.WithTimeout(context.Background(), 30*time.Second)
		b.supervisor.Shutdown(ctx)
		cancel()
	}
}

func (b *GenericControllerBase[T]) WaitForSync(ctx context.Context) bool {
	hasSynced := make([]cache.InformerSynced, 0)
	for _, v := range b.informers {
		hasSynced = append(hasSynced, v.HasSynced)
	}
	for _, v := range b.eventSource {
		hasSynced = append(hasSynced, v.HasSynced)
	}

	return cache.WaitForCacheSync(ctx.Done(), hasSynced...)
}

func (b *GenericControllerBase[T]) EventRecorder() record.EventRecorder {
	return b.recorder
}

func (b *GenericControllerBase[T]) Log() *slog.Logger {
	return b.log
}

func (b *GenericControllerBase[T]) worker(ctx context.Context) {
	for {
		var key string
		select {
		case v, ok := <-b.queue.Get():
			if !ok {
				return
			}
			key = v.(string)
		}
		b.log.Debug("Get next queue", slog.String("key", key))

		err := b.process(ctx, key)
		if err != nil {
			b.log.Info("Failed sync", slog.String("key", key), logger.E(err))
		}
		b.log.Debug("Finished process", slog.String("key", key))
	}
}

func (b *GenericControllerBase[T]) process(workerCtx context.Context, key string) (err error) {
	defer b.queue.Done(key)

	namespace, name, err := cache.SplitMetaNamespaceKey(key)
	if err != nil {
		return xerrors.WithStack(err)
	}
	obj, err := b.getObjectFn(namespace, name)
	if apierrors.IsNotFound(err) {
		return nil
	}
	if err != nil {
		return err
	}

	ctx, cancelFunc := ctxutil.WithTimeout(workerCtx, 30*time.Second)
	defer cancelFunc()

	target := obj.DeepCopyObject().(T)
	objMeta, err := meta.Accessor(target)
	if err != nil {
		return err
	}
	spanName := "Reconcile"
	if !objMeta.GetDeletionTimestamp().IsZero() {
		spanName = "Finalize"
	}
	traceparentAnnotation := objMeta.GetAnnotations()[traceparentAnnotationKey]
	ctx = propagation.TraceContext{}.Extract(ctx, propagation.MapCarrier{traceparentHeader: traceparentAnnotation})
	ctx, span := b.tracer.Start(ctx, spanName, trace.WithAttributes(
		attribute.String("k8s.controller.name", b.name),
		attribute.String("k8s.namespace.name", objMeta.GetNamespace()),
		attribute.String("k8s.object.name", objMeta.GetName()),
		attribute.String("k8s.object.resource_version", objMeta.GetResourceVersion()),
		attribute.Int64("k8s.object.generation", objMeta.GetGeneration()),
	))
	defer func() {
		if err != nil {
			span.RecordError(err)
			span.SetStatus(codes.Error, err.Error())
		}
		span.End()
	}()
	if objMeta.GetDeletionTimestamp().IsZero() {
		var updatedFinalizers bool
		for _, finalizer := range b.finalizers {
			if !containsString(objMeta.GetFinalizers(), finalizer) {
				updatedFinalizers = true
				span.AddEvent("AddFinalizer", trace.WithAttributes(attribute.String("k8s.object.finalizer", finalizer)))
				objMeta.SetFinalizers(append(objMeta.GetFinalizers(), finalizer))
			}
		}
		if updatedFinalizers {
			patchMeta := map[string]any{"finalizers": objMeta.GetFinalizers(), "resourceVersion": objMeta.GetResourceVersion()}
			if v := traceparent(ctx); traceparentAnnotation == "" && v != "" {
				patchMeta["annotations"] = map[string]string{traceparentAnnotationKey: v}
			}
			patch, err := json.Marshal(map[string]any{"metadata": patchMeta})
			if err != nil {
				return xerrors.WithStack(err)
			}
			if _, err := b.patchObjectFn(ctx, objMeta.GetNamespace(), objMeta.GetName(), types.MergePatchType, patch, metav1.PatchOptions{}); err != nil {
				return WrapRetryError(xerrors.WithStack(err))
			}
			return nil
		}
	} else {
		var finalizing bool
		for _, finalizer := range b.finalizers {
			if containsString(objMeta.GetFinalizers(), finalizer) {
				finalizing = true
				break
			}
		}
		if !finalizing {
			logger.Log.Debug("Skip finalize because all finalizers are removed", slog.String("key", key))
			return nil
		}
	}

	reconciler := b.newReconciler()
	if objMeta.GetDeletionTimestamp().IsZero() {
		err = reconciler.Reconcile(ctx, target)
	} else {
		err = reconciler.Finalize(ctx, target)
	}
	if err != nil {
		if errors.Is(err, &RetryError{}) {
			logger.Log.Debug("Retry queue", logger.E(err), slog.String("name", objMeta.GetName()), slog.String("namespace", objMeta.GetNamespace()))
			span.AddEvent("Retry", trace.WithAttributes(attribute.String("error", err.Error())))
			b.queue.AddRateLimited(obj)
			return nil
		}

		return err
	}

	b.queue.Forget(obj)
	return nil
}

func (b *GenericControllerBase[T]) onAdd(obj any) {
	b.enqueue(obj)
}

func (b *GenericControllerBase[T]) onUpdate(old, cur any) {
	oldObj, err := meta.Accessor(old)
	if err != nil {
		return
	}
	curObj, err := meta.Accessor(cur)
	if err != nil {
		return
	}

	if oldObj.GetUID() != curObj.GetUID() {
		if key, err := cache.MetaNamespaceKeyFunc(oldObj); err != nil {
			return
		} else {
			b.onDelete(cache.DeletedFinalStateUnknown{Key: key, Obj: oldObj})
		}
	}

	b.enqueue(cur)

	var statuses [2]string
	for i, v := range []any{old, cur} {
		u, err := runtime.DefaultUnstructuredConverter.ToUnstructured(v)
		if err != nil {
			return
		}
		status, ok := u["status"]
		if !ok {
			return
		}
		buf, err := json.Marshal(status)
		if err != nil {
			return
		}
		statuses[i] = string(buf)
	}
	if statuses[0] == statuses[1] {
		return
	}
	_, span := b.tracer.Start(context.Background(), "StatusChanged", trace.WithAttributes(
		attribute.String("k8s.controller.name", b.name),
		attribute.String("k8s.namespace.name", curObj.GetNamespace()),
		attribute.String("k8s.object.name", curObj.GetName()),
		attribute.String("k8s.object.resource_version", curObj.GetResourceVersion()),
		attribute.Int64("k8s.object.generation", curObj.GetGeneration()),
		attribute.String("k8s.object.status.old", statuses[0]),
		attribute.String("k8s.object.status.new", statuses[1]),
	))
	span.End()
}

func (b *GenericControllerBase[T]) onDelete(obj any) {
	dfsu, ok := obj.(cache.DeletedFinalStateUnknown)
	if ok {
		b.enqueue(dfsu.Key)
		return
	}

	b.enqueue(obj)
}

func (b *GenericControllerBase[T]) enqueue(obj any) {
	key, err := cache.MetaNamespaceKeyFunc(obj)
	if err != nil {
		return
	}
	b.Log().Debug("Enqueue", slog.String("key", key))
	b.queue.Add(key)
}

// SpanProcessor buffers the spans of the reconciliation and passes them to the next processor
// only when the reconciliation changed something or failed.
// The spans of the other traces are dropped unless they are created by the controller itself.
// The reconciliations may share the trace through the annotation, so the spans are buffered per the reconciliation span.
type SpanProcessor struct {
	next sdktrace.SpanProcessor

	mu    sync.Mutex
	roots map[trace.SpanID]trace.SpanID
	spans map[trace.SpanID][]sdktrace.ReadOnlySpan
}

func NewSpanProcessor(next sdktrace.SpanProcessor) *SpanProcessor {
	return &SpanProcessor{next: next, roots: make(map[trace.SpanID]trace.SpanID), spans: make(map[trace.SpanID][]sdktrace.ReadOnlySpan)}
}

func (p *SpanProcessor) OnStart(parent context.Context, s sdktrace.ReadWriteSpan) {
	spanID := s.SpanContext().SpanID()
	p.mu.Lock()
	if (!s.Parent().IsValid() || s.Parent().IsRemote()) && s.InstrumentationScope().Name == tracerName && (s.Name() == "Reconcile" || s.Name() == "Finalize") {
		p.roots[spanID] = spanID
		p.spans[spanID] = nil
	} else if root, ok := p.roots[s.Parent().SpanID()]; ok {
		p.roots[spanID] = root
	}
	p.mu.Unlock()
	p.next.OnStart(parent, s)
}

func (p *SpanProcessor) OnEnd(s sdktrace.ReadOnlySpan) {
	spanID := s.SpanContext().SpanID()
	p.mu.Lock()
	root := p.roots[spanID]
	delete(p.roots, spanID)
	spans, ok := p.spans[root]
	if !ok {
		p.mu.Unlock()
		if s.InstrumentationScope().Name == tracerName {
			p.next.OnEnd(s)
		}
		return
	}
	spans = append(spans, s)
	if root != spanID {
		p.spans[root] = spans
		p.mu.Unlock()
		return
	}
	delete(p.spans, root)
	p.mu.Unlock()

	export := s.Status().Code == codes.Error
	for _, span := range spans {
		for _, kv := range span.Attributes() {
			switch kv.Key {
			case changedAttributeKey:
				export = export || kv.Value.AsBool()
			case clientVerbKey:
				export = export || slices.Contains([]string{"create", "update", "patch", "delete"}, kv.Value.AsString())
			case semconv.HTTPRequestMethodKey:
				export = export || !slices.Contains([]string{http.MethodGet, http.MethodHead, http.MethodOptions}, kv.Value.AsString())
			}
		}
	}
	if !export {
		return
	}
	for _, span := range spans {
		p.next.OnEnd(span)
	}
}

func (p *SpanProcessor) Shutdown(ctx context.Context) error {
	return p.next.Shutdown(ctx)
}

func (p *SpanProcessor) ForceFlush(ctx context.Context) error {
	return p.next.ForceFlush(ctx)
}

// MarkChanged records that the reconciliation changed the external resource.
// The reconciler should call it when it calls the API which changes the resource without HTTP.
func MarkChanged(ctx context.Context) {
	trace.SpanFromContext(ctx).SetAttributes(changedAttributeKey.Bool(true))
}
