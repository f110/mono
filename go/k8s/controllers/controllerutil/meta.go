package controllerutil

import (
	"context"
	"slices"

	"go.f110.dev/kubeproto/go/apis/metav1"
	"k8s.io/apimachinery/pkg/runtime"
)

func SetOwner(obj runtime.Object, owner runtime.Object, scheme *runtime.Scheme) {
	objMeta, ok := obj.(metav1.Object)
	if !ok {
		return
	}
	ownerMeta, ok := owner.(metav1.Object)
	if !ok {
		return
	}
	if metav1.IsControlledBy(objMeta, ownerMeta) {
		return
	}

	gvks, _, err := scheme.ObjectKinds(owner)
	if err != nil {
		return
	}
	if len(gvks) != 1 {
		return
	}
	ref := metav1.NewControllerRef(*ownerMeta.GetObjectMeta(), gvks[0])
	objMeta.GetObjectMeta().OwnerReferences = append(objMeta.GetObjectMeta().OwnerReferences, ref)
}

// InjectTraceContext writes the trace context of ctx to the annotation of obj when obj has the controller reference.
// The reconciler should call it before creating obj so that the reconciliation of obj becomes the child of the current one.
func InjectTraceContext(ctx context.Context, obj runtime.Object) {
	m, ok := obj.(metav1.Object)
	if !ok {
		return
	}
	objMeta := m.GetObjectMeta()
	if !slices.ContainsFunc(objMeta.OwnerReferences, func(v metav1.OwnerReference) bool { return v.Controller }) {
		return
	}
	if v := traceparent(ctx); v != "" {
		metav1.SetMetadataAnnotation(objMeta, traceparentAnnotationKey, v)
	}
}
