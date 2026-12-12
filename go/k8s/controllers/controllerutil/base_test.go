package controllerutil

import (
	"context"
	"testing"
	"time"

	"go.f110.dev/kubeproto/go/apis/metav1"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/sdk/trace/tracetest"
	"go.opentelemetry.io/otel/trace"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"

	"go.f110.dev/mono/go/api/natsv1alpha1"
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

		actions := apiClient.Actions()
		assertion.MustLen(t, actions, 1)
		action := actions[0].(k8stesting.PatchAction)
		assertion.Equal(t, action.GetPatchType(), types.MergePatchType)
		assertion.Equal(t, string(action.GetPatch()), `{"metadata":{"finalizers":["other","test"],"resourceVersion":"1"}}`)
		updated, err := apiClient.NatsV1alpha1.GetJetStream(context.Background(), metav1.NamespaceDefault, "test", metav1.GetOptions{})
		assertion.MustNoError(t, err)
		assertion.Equal(t, updated.Finalizers, []string{"other", "test"})
		assertion.Equal(t, updated.Spec, target.Spec)

		spans := recorder.Ended()
		assertion.MustLen(t, spans, 1)
		assertion.Equal(t, spans[0].Name(), "Reconcile")
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.controller.name", "test"))
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.namespace.name", "default"))
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.object.name", "test"))
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.object.resource_version", "1"))
		assertion.MustLen(t, spans[0].Events(), 1)
		assertion.Equal(t, spans[0].Events()[0].Name, "AddFinalizer")
	})

	t.Run("StatusChanged", func(t *testing.T) {
		recorder.Reset()
		b := NewGenericControllerBase[*natsv1alpha1.JetStream]("test", nil, fake.NewClientset(), nil, nil, nil, nil, nil)
		old := &natsv1alpha1.JetStream{
			ObjectMeta: metav1.ObjectMeta{Name: "test", Namespace: metav1.NamespaceDefault, UID: "uid", ResourceVersion: "1"},
		}
		cur := old.DeepCopy()
		cur.ResourceVersion = "2"
		cur.Status.Phase = natsv1alpha1.JetStreamPhaseReady

		b.onUpdate(old, cur)

		spans := recorder.Ended()
		assertion.MustLen(t, spans, 1)
		assertion.Equal(t, spans[0].Name(), "StatusChanged")
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.object.status.old", `{}`))
		assertion.Contains(t, spans[0].Attributes(), attribute.String("k8s.object.status.new", `{"phase":"Ready"}`))

		recorder.Reset()
		unchanged := cur.DeepCopy()
		unchanged.ResourceVersion = "3"
		b.onUpdate(cur, unchanged)
		assertion.Len(t, recorder.Ended(), 0)
	})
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
