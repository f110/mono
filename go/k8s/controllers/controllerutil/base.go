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
	tracerName          = "go.f110.dev/mono/go/k8s/controllers/controllerutil"
	changedAttributeKey = attribute.Key("k8s.controller.changed")
	clientVerbKey       = attribute.Key("k8s.client.verb")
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

type ControllerBase struct {
	queue      *WorkQueue
	supervisor *parallel.Supervisor
	recorder   record.EventRecorder
	log        *slog.Logger

	impl        Controller
	reconciler  Reconciler
	eventSource []cache.SharedIndexInformer
	informers   []cache.SharedIndexInformer
	finalizers  []string
}

func NewBase(
	name string,
	v Controller,
	k8sClient kubernetes.Interface,
	eventSource []cache.SharedIndexInformer,
	informers []cache.SharedIndexInformer,
	finalizers []string,
) *ControllerBase {
	log := logger.Log.With(slog.String("logger", name))
	eventBroadcaster := record.NewBroadcaster()
	eventBroadcaster.StartLogging(func(format string, args ...any) {
		log.Info(fmt.Sprintf(format, args...))
	})
	eventBroadcaster.StartRecordingToSink(&typedcorev1.EventSinkImpl{Interface: k8sClient.CoreV1().Events("")})
	recorder := eventBroadcaster.NewRecorder(client.Scheme, corev1.EventSource{Component: name})

	var r Reconciler
	if fn, ok := v.(interface {
		NewReconciler(log *slog.Logger) Reconciler
	}); ok {
		r = fn.NewReconciler(log)
	}

	return &ControllerBase{
		queue:       NewWorkQueue(name),
		recorder:    recorder,
		log:         log,
		impl:        v,
		reconciler:  r,
		eventSource: eventSource,
		informers:   informers,
		finalizers:  finalizers,
	}
}

func (b *ControllerBase) StartWorkers(ctx context.Context, workers int) {
	hasSynced := make([]cache.InformerSynced, 0)
	for _, v := range b.informers {
		hasSynced = append(hasSynced, v.HasSynced)
	}
	for _, v := range b.eventSource {
		hasSynced = append(hasSynced, v.HasSynced)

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

func (b *ControllerBase) Shutdown() {
	b.queue.Shutdown()

	if b.supervisor != nil {
		ctx, cancel := ctxutil.WithTimeout(context.Background(), 30*time.Second)
		b.supervisor.Shutdown(ctx)
		cancel()
	}
}

func (b *ControllerBase) WaitForSync(ctx context.Context) bool {
	hasSynced := make([]cache.InformerSynced, 0)
	for _, v := range b.informers {
		hasSynced = append(hasSynced, v.HasSynced)
	}
	for _, v := range b.eventSource {
		hasSynced = append(hasSynced, v.HasSynced)
	}

	return cache.WaitForCacheSync(ctx.Done(), hasSynced...)
}

func (b *ControllerBase) EventRecorder() record.EventRecorder {
	return b.recorder
}

func (b *ControllerBase) Log() *slog.Logger {
	return b.log
}

func (b *ControllerBase) worker(ctx context.Context) {
	for {
		var obj any
		select {
		case v, ok := <-b.queue.Get():
			if !ok {
				return
			}
			obj = v
		}
		b.log.Debug("Get next queue", slog.Any("queue", obj))

		err := b.process(obj.(string))
		if err != nil {
			b.log.Info("Failed sync", slog.String("key", obj.(string)), logger.E(err))
		}
	}
}

func (b *ControllerBase) process(key string) error {
	defer b.queue.Done(key)

	ctx, cancelFunc := ctxutil.WithTimeout(context.Background(), 30*time.Second)
	defer cancelFunc()
	obj, err := b.impl.GetObject(key)
	if err != nil {
		return err
	}
	if obj == nil {
		return nil
	}

	objMeta, err := meta.Accessor(obj)
	if err != nil {
		return err
	}
	if len(b.finalizers) > 0 {
		if objMeta.GetDeletionTimestamp().IsZero() {
			for _, finalizer := range b.finalizers {
				if !containsString(objMeta.GetFinalizers(), finalizer) {
					objMeta.SetFinalizers(append(objMeta.GetFinalizers(), finalizer))
					if v, err := b.impl.UpdateObject(ctx, obj); err != nil {
						return err
					} else {
						obj = v
					}
				}
			}
		}
	}

	if objMeta.GetDeletionTimestamp().IsZero() {
		if b.reconciler != nil {
			err = b.reconciler.Reconcile(ctx, obj)
		} else {
			err = b.impl.Reconcile(ctx, obj)
		}
	} else {
		if b.reconciler != nil {
			err = b.reconciler.Finalize(ctx, obj)
		} else {
			err = b.impl.Finalize(ctx, obj)
		}
	}
	if err != nil {
		if errors.Is(err, &RetryError{}) {
			b.queue.AddRateLimited(key)
			return nil
		}

		return err
	}

	b.queue.Forget(key)
	return nil
}

func (b *ControllerBase) onAdd(obj any) {
	b.enqueue(obj)
}

func (b *ControllerBase) onUpdate(old, cur any) {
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
}

func (b *ControllerBase) onDelete(obj any) {
	dfsu, ok := obj.(cache.DeletedFinalStateUnknown)
	if ok {
		b.enqueue(dfsu.Key)
		return
	}

	b.enqueue(obj)
}

func (b *ControllerBase) enqueue(obj any) {
	keys := b.impl.ObjectToKeys(obj)
	for _, v := range keys {
		if v == "" {
			continue
		}
		b.queue.Add(v)
	}
}

func containsString(v []string, s string) bool {
	return slices.Contains(v, s)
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
			patch, err := json.Marshal(map[string]any{
				"metadata": map[string]any{"finalizers": objMeta.GetFinalizers(), "resourceVersion": objMeta.GetResourceVersion()},
			})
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
type SpanProcessor struct {
	next sdktrace.SpanProcessor

	mu     sync.Mutex
	traces map[trace.TraceID][]sdktrace.ReadOnlySpan
}

func NewSpanProcessor(next sdktrace.SpanProcessor) *SpanProcessor {
	return &SpanProcessor{next: next, traces: make(map[trace.TraceID][]sdktrace.ReadOnlySpan)}
}

func (p *SpanProcessor) OnStart(parent context.Context, s sdktrace.ReadWriteSpan) {
	if !s.Parent().IsValid() && s.InstrumentationScope().Name == tracerName && (s.Name() == "Reconcile" || s.Name() == "Finalize") {
		p.mu.Lock()
		p.traces[s.SpanContext().TraceID()] = nil
		p.mu.Unlock()
	}
	p.next.OnStart(parent, s)
}

func (p *SpanProcessor) OnEnd(s sdktrace.ReadOnlySpan) {
	traceID := s.SpanContext().TraceID()
	p.mu.Lock()
	spans, ok := p.traces[traceID]
	if !ok {
		p.mu.Unlock()
		if s.InstrumentationScope().Name == tracerName {
			p.next.OnEnd(s)
		}
		return
	}
	spans = append(spans, s)
	if s.Parent().IsValid() {
		p.traces[traceID] = spans
		p.mu.Unlock()
		return
	}
	delete(p.traces, traceID)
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
