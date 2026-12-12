package controllerutil

import (
	"context"
	"fmt"
	"testing"
	"time"

	"go.f110.dev/kubeproto/go/apis/corev1"
	"go.f110.dev/kubeproto/go/apis/metav1"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/sdk/trace/tracetest"
	"go.opentelemetry.io/otel/trace"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"

	"go.f110.dev/mono/go/api/natsv1alpha1"
	"go.f110.dev/mono/go/k8s/client"
	"go.f110.dev/mono/go/k8s/client/testingclient"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/testing/assertion"
)

func TestGenericControllerBase(t *testing.T) {
	logger.Init()
	recorder := tracetest.NewSpanRecorder()
	otel.SetTracerProvider(sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(recorder)))

	t.Run("AddFinalizer", func(t *testing.T) {
		recorder.Reset()
		apiClient := testingclient.NewSet()
		target := &natsv1alpha1.JetStream{
			ObjectMeta: metav1.ObjectMeta{Name: "test", Namespace: metav1.NamespaceDefault, ResourceVersion: "1", Finalizers: []string{"other"}},
			Spec:       natsv1alpha1.JetStreamSpec{MaxAge: &metav1.Duration{Duration: time.Hour}},
		}
		assertion.MustNoError(t, apiClient.Tracker().Add(target))
		b := NewGenericControllerBase[*natsv1alpha1.JetStream](
			"test",
			nil,
			fake.NewClientset(),
			nil,
			nil,
			[]string{"test"},
			func(_, _ string) (*natsv1alpha1.JetStream, error) { return target, nil },
			apiClient.NatsV1alpha1.PatchJetStream,
		)

		err := b.process(context.Background(), "default/test")
		assertion.MustNoError(t, err)

		spans := recorder.Ended()
		assertion.MustLen(t, spans, 1)
		sc := spans[0].SpanContext()
		traceparent := fmt.Sprintf("00-%s-%s-01", sc.TraceID(), sc.SpanID())

		actions := apiClient.Actions()
		assertion.MustLen(t, actions, 1)
		action := actions[0].(k8stesting.PatchAction)
		assertion.Equal(t, action.GetPatchType(), types.MergePatchType)
		assertion.Equal(t, string(action.GetPatch()),
			fmt.Sprintf(`{"metadata":{"annotations":{"tracing.k8s.io/traceparent":%q},"finalizers":["other","test"],"resourceVersion":"1"}}`, traceparent))
		updated, err := apiClient.NatsV1alpha1.GetJetStream(context.Background(), metav1.NamespaceDefault, "test", metav1.GetOptions{})
		assertion.MustNoError(t, err)
		assertion.Equal(t, updated.Finalizers, []string{"other", "test"})
		assertion.Equal(t, updated.Annotations, map[string]string{"tracing.k8s.io/traceparent": traceparent})
		assertion.Equal(t, updated.Spec, target.Spec)

		assertion.Equal(t, spans[0].Name(), "Reconcile")
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.controller.name", "test"))
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.namespace.name", "default"))
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.object.name", "test"))
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.object.resource_version", "1"))
		assertion.MustLen(t, spans[0].Events(), 1)
		assertion.Equal(t, spans[0].Events()[0].Name, "AddFinalizer")
		assertion.Len(t, spans[0].Links(), 0)
	})

	t.Run("CreatedByOtherController", func(t *testing.T) {
		recorder.Reset()
		apiClient := testingclient.NewSet()
		parent := trace.NewSpanContext(trace.SpanContextConfig{
			TraceID:    trace.TraceID{0x01},
			SpanID:     trace.SpanID{0x02},
			TraceFlags: trace.FlagsSampled,
		})
		target := &natsv1alpha1.JetStream{
			ObjectMeta: metav1.ObjectMeta{
				Name:            "test",
				Namespace:       metav1.NamespaceDefault,
				ResourceVersion: "1",
				Annotations:     map[string]string{"tracing.k8s.io/traceparent": fmt.Sprintf("00-%s-%s-01", parent.TraceID(), parent.SpanID())},
			},
		}
		assertion.MustNoError(t, apiClient.Tracker().Add(target))
		b := NewGenericControllerBase[*natsv1alpha1.JetStream](
			"test",
			nil,
			fake.NewClientset(),
			nil,
			nil,
			[]string{"test"},
			func(_, _ string) (*natsv1alpha1.JetStream, error) { return target, nil },
			apiClient.NatsV1alpha1.PatchJetStream,
		)

		err := b.process(context.Background(), "default/test")
		assertion.MustNoError(t, err)

		actions := apiClient.Actions()
		assertion.MustLen(t, actions, 1)
		assertion.Equal(t, string(actions[0].(k8stesting.PatchAction).GetPatch()), `{"metadata":{"finalizers":["test"],"resourceVersion":"1"}}`)

		spans := recorder.Ended()
		assertion.MustLen(t, spans, 1)
		assertion.True(t, spans[0].Parent().IsRemote())
		assertion.Equal(t, spans[0].Parent().SpanID(), parent.SpanID())
		assertion.Equal(t, spans[0].SpanContext().TraceID(), parent.TraceID())
		assertion.Len(t, spans[0].Links(), 0)
	})

	t.Run("Finalize", func(t *testing.T) {
		recorder.Reset()
		apiClient := testingclient.NewSet()
		parent := trace.NewSpanContext(trace.SpanContextConfig{
			TraceID:    trace.TraceID{0x01},
			SpanID:     trace.SpanID{0x02},
			TraceFlags: trace.FlagsSampled,
		})
		now := metav1.Now()
		target := &natsv1alpha1.JetStream{
			ObjectMeta: metav1.ObjectMeta{
				Name:              "test",
				Namespace:         metav1.NamespaceDefault,
				ResourceVersion:   "1",
				DeletionTimestamp: &now,
				Annotations:       map[string]string{"tracing.k8s.io/traceparent": fmt.Sprintf("00-%s-%s-01", parent.TraceID(), parent.SpanID())},
			},
		}
		b := NewGenericControllerBase[*natsv1alpha1.JetStream](
			"test",
			nil,
			fake.NewClientset(),
			nil,
			nil,
			[]string{"test"},
			func(_, _ string) (*natsv1alpha1.JetStream, error) { return target, nil },
			apiClient.NatsV1alpha1.PatchJetStream,
		)

		err := b.process(context.Background(), "default/test")
		assertion.MustNoError(t, err)

		spans := recorder.Ended()
		assertion.MustLen(t, spans, 1)
		assertion.Equal(t, spans[0].Name(), "Finalize")
		assertion.Equal(t, spans[0].SpanContext().TraceID(), parent.TraceID())
		assertion.Equal(t, spans[0].Parent().SpanID(), parent.SpanID())
	})

	t.Run("StatusChanged", func(t *testing.T) {
		recorder.Reset()
		parent := trace.NewSpanContext(trace.SpanContextConfig{
			TraceID:    trace.TraceID{0x01},
			SpanID:     trace.SpanID{0x02},
			TraceFlags: trace.FlagsSampled,
		})
		target := &natsv1alpha1.JetStream{
			ObjectMeta: metav1.ObjectMeta{
				Name:            "test",
				Namespace:       metav1.NamespaceDefault,
				ResourceVersion: "1",
				Annotations:     map[string]string{"tracing.k8s.io/traceparent": fmt.Sprintf("00-%s-%s-01", parent.TraceID(), parent.SpanID())},
			},
		}
		b := NewGenericControllerBase[*natsv1alpha1.JetStream](
			"test",
			func() GenericReconciler[*natsv1alpha1.JetStream] {
				return &fakeReconciler[*natsv1alpha1.JetStream]{reconcile: func(_ context.Context, obj *natsv1alpha1.JetStream) error {
					obj.Status.Phase = natsv1alpha1.JetStreamPhaseReady
					return nil
				}}
			},
			fake.NewClientset(),
			nil,
			nil,
			nil,
			func(_, _ string) (*natsv1alpha1.JetStream, error) { return target, nil },
			nil,
		)

		err := b.process(context.Background(), "default/test")
		assertion.MustNoError(t, err)

		spans := recorder.Ended()
		assertion.MustLen(t, spans, 2)
		assertion.Equal(t, spans[0].Name(), "StatusChanged")
		assertion.Equal(t, spans[1].Name(), "Reconcile")
		assertion.Equal(t, spans[0].SpanContext().TraceID(), parent.TraceID())
		assertion.Equal(t, spans[0].Parent().SpanID(), spans[1].SpanContext().SpanID())
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.object.status.old", `{}`))
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.object.status.new", `{"phase":"Ready"}`))
	})

	t.Run("StatusUnchanged", func(t *testing.T) {
		recorder.Reset()
		target := &natsv1alpha1.JetStream{
			ObjectMeta: metav1.ObjectMeta{Name: "test", Namespace: metav1.NamespaceDefault, ResourceVersion: "1"},
			Status:     natsv1alpha1.JetStreamStatus{Phase: natsv1alpha1.JetStreamPhaseReady},
		}
		b := NewGenericControllerBase[*natsv1alpha1.JetStream](
			"test",
			func() GenericReconciler[*natsv1alpha1.JetStream] {
				return &fakeReconciler[*natsv1alpha1.JetStream]{reconcile: func(_ context.Context, _ *natsv1alpha1.JetStream) error { return nil }}
			},
			fake.NewClientset(),
			nil,
			nil,
			nil,
			func(_, _ string) (*natsv1alpha1.JetStream, error) { return target, nil },
			nil,
		)

		err := b.process(context.Background(), "default/test")
		assertion.MustNoError(t, err)

		spans := recorder.Ended()
		assertion.MustLen(t, spans, 1)
		assertion.Equal(t, spans[0].Name(), "Reconcile")
	})
}

type fakeReconciler[T runtime.Object] struct {
	reconcile func(ctx context.Context, obj T) error
}

func (r *fakeReconciler[T]) Reconcile(ctx context.Context, obj T) error {
	return r.reconcile(ctx, obj)
}

func (*fakeReconciler[T]) Finalize(_ context.Context, _ T) error {
	return nil
}

func TestSpanProcessor(t *testing.T) {
	cases := []struct {
		Name     string
		Process  func(ctx context.Context, tracer trace.Tracer)
		Exported []string
	}{
		{
			Name: "OnlyRead",
			Process: func(ctx context.Context, tracer trace.Tracer) {
				_, span := tracer.Start(ctx, "get secrets", trace.WithAttributes(attribute.String("k8s.client.verb", "get")))
				span.End()
				_, span = tracer.Start(ctx, "HTTP GET", trace.WithAttributes(attribute.String("http.request.method", "GET")))
				span.End()
			},
		},
		{
			Name: "UpdateObject",
			Process: func(ctx context.Context, tracer trace.Tracer) {
				_, span := tracer.Start(ctx, "update secrets", trace.WithAttributes(attribute.String("k8s.client.verb", "update")))
				span.End()
			},
			Exported: []string{"update secrets", "Reconcile"},
		},
		{
			Name: "WriteExternalHTTPAPI",
			Process: func(ctx context.Context, tracer trace.Tracer) {
				_, span := tracer.Start(ctx, "HTTP POST", trace.WithAttributes(attribute.String("http.request.method", "POST")))
				span.End()
			},
			Exported: []string{"HTTP POST", "Reconcile"},
		},
		{
			Name: "MarkChanged",
			Process: func(ctx context.Context, _ trace.Tracer) {
				MarkChanged(ctx)
			},
			Exported: []string{"Reconcile"},
		},
		{
			Name: "Error",
			Process: func(ctx context.Context, _ trace.Tracer) {
				trace.SpanFromContext(ctx).SetStatus(codes.Error, "failed")
			},
			Exported: []string{"Reconcile"},
		},
	}

	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			recorder := tracetest.NewSpanRecorder()
			tp := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(NewSpanProcessor(recorder)))
			tracer := tp.Tracer(tracerName)

			ctx, span := tracer.Start(context.Background(), "Reconcile")
			tc.Process(ctx, tp.Tracer("other"))
			span.End()

			var names []string
			for _, v := range recorder.Ended() {
				names = append(names, v.Name())
			}
			assertion.Equal(t, names, tc.Exported)
		})
	}

	t.Run("RemoteParent", func(t *testing.T) {
		recorder := tracetest.NewSpanRecorder()
		tp := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(NewSpanProcessor(recorder)))
		parent := trace.NewSpanContext(trace.SpanContextConfig{TraceID: trace.TraceID{0x01}, SpanID: trace.SpanID{0x02}, TraceFlags: trace.FlagsSampled, Remote: true})

		ctx, span := tp.Tracer(tracerName).Start(trace.ContextWithRemoteSpanContext(context.Background(), parent), "Reconcile")
		_, child := tp.Tracer("other").Start(ctx, "get secrets", trace.WithAttributes(attribute.String("k8s.client.verb", "get")))
		child.End()
		span.End()

		assertion.Len(t, recorder.Ended(), 0)
	})

	t.Run("ConcurrentReconcileInSameTrace", func(t *testing.T) {
		recorder := tracetest.NewSpanRecorder()
		tp := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(NewSpanProcessor(recorder)))
		parent := trace.NewSpanContext(trace.SpanContextConfig{TraceID: trace.TraceID{0x01}, SpanID: trace.SpanID{0x02}, TraceFlags: trace.FlagsSampled, Remote: true})
		parentCtx := trace.ContextWithRemoteSpanContext(context.Background(), parent)

		readCtx, read := tp.Tracer(tracerName).Start(parentCtx, "Reconcile")
		updateCtx, update := tp.Tracer(tracerName).Start(parentCtx, "Reconcile")
		_, child := tp.Tracer("other").Start(updateCtx, "update secrets", trace.WithAttributes(attribute.String("k8s.client.verb", "update")))
		child.End()
		_, child = tp.Tracer("other").Start(readCtx, "get secrets", trace.WithAttributes(attribute.String("k8s.client.verb", "get")))
		child.End()
		read.End()
		update.End()

		var names []string
		for _, v := range recorder.Ended() {
			names = append(names, v.Name())
		}
		assertion.Equal(t, names, []string{"update secrets", "Reconcile"})
	})

	t.Run("NotReconcile", func(t *testing.T) {
		recorder := tracetest.NewSpanRecorder()
		tp := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(NewSpanProcessor(recorder)))

		_, span := tp.Tracer(tracerName).Start(context.Background(), "StatusChanged")
		span.End()

		assertion.MustLen(t, recorder.Ended(), 1)
	})

	t.Run("OtherTracerWithoutParent", func(t *testing.T) {
		recorder := tracetest.NewSpanRecorder()
		tp := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(NewSpanProcessor(recorder)))

		_, span := tp.Tracer("other").Start(context.Background(), "watch pods")
		span.End()

		assertion.Len(t, recorder.Ended(), 0)
	})
}

func TestInjectTraceContext(t *testing.T) {
	tp := sdktrace.NewTracerProvider()
	ctx, span := tp.Tracer(tracerName).Start(context.Background(), "Reconcile")
	defer span.End()
	sc := span.SpanContext()
	traceparent := fmt.Sprintf("00-%s-%s-01", sc.TraceID(), sc.SpanID())
	owner := &natsv1alpha1.JetStream{ObjectMeta: metav1.ObjectMeta{Name: "owner", Namespace: metav1.NamespaceDefault, UID: "uid"}}

	t.Run("ControlledBy", func(t *testing.T) {
		secret := &corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: "test", Namespace: metav1.NamespaceDefault}}
		SetOwner(secret, owner, client.Scheme)

		InjectTraceContext(ctx, secret)

		assertion.Equal(t, secret.Annotations, map[string]string{"tracing.k8s.io/traceparent": traceparent})
	})

	t.Run("NotControlled", func(t *testing.T) {
		secret := &corev1.Secret{ObjectMeta: metav1.ObjectMeta{
			Name:            "test",
			Namespace:       metav1.NamespaceDefault,
			OwnerReferences: []metav1.OwnerReference{{Name: "owner", UID: "uid"}},
		}}

		InjectTraceContext(ctx, secret)

		assertion.Len(t, secret.Annotations, 0)
	})
}
