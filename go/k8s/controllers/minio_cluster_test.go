package controllers

import (
	"net/http"
	"regexp"
	"testing"

	"github.com/jarcoal/httpmock"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.f110.dev/kubeproto/go/apis/corev1"
	"k8s.io/apimachinery/pkg/api/resource"
	"k8s.io/apimachinery/pkg/util/intstr"

	"go.f110.dev/mono/go/api/miniov1alpha1"
	"go.f110.dev/mono/go/k8s/controllers/controllertest"
	"go.f110.dev/mono/go/k8s/k8sfactory"
)

func TestMinIOClusterController_Reconcile(t *testing.T) {
	runner := controllertest.NewGenericTestRunner[*miniov1alpha1.MinIOCluster]()
	controller := NewMinIOClusterController(
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
		runner.CoreSharedInformerFactory,
		runner.Factory,
		nil,
		false,
	)

	target := minioClusterFixture()
	err := runner.Reconcile(controller.newReconciler(), target)
	require.NoError(t, err)

	runner.AssertCreateAction(t, k8sfactory.PersistentVolumeClaimFactory(nil,
		k8sfactory.Namef("%s-data-1", target.Name)))
	runner.AssertCreateAction(t, k8sfactory.PodFactory(nil,
		k8sfactory.Namef("%s-1", target.Name)))
	runner.AssertCreateAction(t, k8sfactory.ServiceFactory(nil,
		k8sfactory.Name(target.Name)))
	runner.AssertCreateAction(t, k8sfactory.SecretFactory(nil,
		k8sfactory.Name(target.Name)))
	runner.AssertUpdateAction(t, "status", target)
	runner.AssertNoUnexpectedAction(t)
}

func TestMinIOClusterController_ReconcileUnchanged(t *testing.T) {
	runner := controllertest.NewGenericTestRunner[*miniov1alpha1.MinIOCluster]()
	controller := NewMinIOClusterController(
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
		runner.CoreSharedInformerFactory,
		runner.Factory,
		nil,
		false,
	)
	mockTransport := httpmock.NewMockTransport()
	controller.transport = mockTransport
	mockTransport.RegisterRegexpResponder(http.MethodGet, regexp.MustCompile(`/bucket1/\?policy=$`), httpmock.NewStringResponder(http.StatusOK, ""))
	mockTransport.RegisterRegexpResponder(
		http.MethodGet,
		regexp.MustCompile(`/bucket1/\?location=$`),
		httpmock.NewStringResponder(http.StatusOK, `<?xml version="1.0" encoding="UTF-8"?>
<LocationConstraint>us-east-1</LocationConstraint>`),
	)
	mockTransport.RegisterRegexpResponder(http.MethodHead, regexp.MustCompile(`/bucket1/$`), httpmock.NewStringResponder(http.StatusOK, ""))
	mockTransport.RegisterRegexpResponder(http.MethodDelete, regexp.MustCompile(`/bucket1/\?policy=$`), httpmock.NewStringResponder(http.StatusNoContent, ""))

	target := minioClusterFixture()
	target.Namespace = "default"
	target.Spec.Buckets = []miniov1alpha1.MinIOClusterBucket{{Name: "bucket1", Policy: miniov1alpha1.BucketPolicyPrivate}}
	target.Status.Phase = miniov1alpha1.ClusterPhaseRunning
	target.Status.Ready = true
	r := controller.newReconciler().(*minIOClusterReconciler)
	pod := r.pod(target, 1)
	pod.Spec.NodeName = "node1"
	pod.Status = &corev1.PodStatus{}
	k8sfactory.Ready(pod)
	svc := r.services(target)[0]
	svc.ResourceVersion = "1"
	svc.Spec.ClusterIP = "10.0.0.1"
	for i, p := range svc.Spec.Ports {
		svc.Spec.Ports[i].TargetPort = new(intstr.FromInt32(int32(p.Port)))
	}
	runner.RegisterFixture(r.pvc(target, 1), pod, svc, r.secret(target))

	err := runner.Reconcile(r, target)
	require.NoError(t, err)

	runner.AssertNoUnexpectedAction(t)
	assert.Zero(t, mockTransport.GetCallCountInfo()[`DELETE =~/bucket1/\?policy=$`])
}

func TestMinIOClusterController_ReconcilePodChanged(t *testing.T) {
	runner := controllertest.NewGenericTestRunner[*miniov1alpha1.MinIOCluster]()
	controller := NewMinIOClusterController(
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
		runner.CoreSharedInformerFactory,
		runner.Factory,
		nil,
		false,
	)

	target := minioClusterFixture()
	target.Namespace = "default"
	target.Spec.Image = "minio:new"
	r := controller.newReconciler().(*minIOClusterReconciler)
	pod := r.pod(target, 1)
	pod.Spec.NodeName = "node1"
	pod.Spec.Containers[0].Image = "minio:old"
	pod.Status = &corev1.PodStatus{}
	svc := r.services(target)[0]
	svc.ResourceVersion = "1"
	runner.RegisterFixture(r.pvc(target, 1), pod, svc, r.secret(target))

	err := runner.Reconcile(r, target)
	require.NoError(t, err)

	runner.AssertDeleteAction(t, pod)
	runner.AssertCreateAction(t, pod)
	runner.AssertUpdateAction(t, "status", target)
	runner.AssertNoUnexpectedAction(t)
	for _, v := range runner.Actions {
		if p, ok := v.Object.(*corev1.Pod); ok && v.Verb == controllertest.ActionCreate {
			assert.Equal(t, "minio:new", p.Spec.Containers[0].Image)
		}
	}
}

func TestMinIOClusterController_ReconcilePodResources(t *testing.T) {
	cases := []struct {
		Name           string
		Resources      *corev1.ResourceRequirements
		PodResources   *corev1.ResourceRequirements
		Recreate       bool
		CreatedRequest map[string]resource.Quantity
	}{
		{
			Name:           "Set resources",
			Resources:      &corev1.ResourceRequirements{Requests: map[string]resource.Quantity{"memory": resource.MustParse("2Gi")}},
			Recreate:       true,
			CreatedRequest: map[string]resource.Quantity{"memory": resource.MustParse("2Gi")},
		},
		{
			Name:      "Change resources",
			Resources: &corev1.ResourceRequirements{Requests: map[string]resource.Quantity{"memory": resource.MustParse("3Gi")}},
			PodResources: &corev1.ResourceRequirements{
				Requests: map[string]resource.Quantity{"memory": resource.MustParse("2Gi")},
			},
			Recreate:       true,
			CreatedRequest: map[string]resource.Quantity{"memory": resource.MustParse("3Gi")},
		},
		{
			Name:         "No resources",
			PodResources: &corev1.ResourceRequirements{},
		},
		{
			Name:      "Requests are defaulted to limits",
			Resources: &corev1.ResourceRequirements{Limits: map[string]resource.Quantity{"memory": resource.MustParse("3Gi")}},
			PodResources: &corev1.ResourceRequirements{
				Limits:   map[string]resource.Quantity{"memory": resource.MustParse("3072Mi")},
				Requests: map[string]resource.Quantity{"memory": resource.MustParse("3072Mi")},
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			runner := controllertest.NewGenericTestRunner[*miniov1alpha1.MinIOCluster]()
			controller := NewMinIOClusterController(
				&runner.CoreClient.Set,
				runner.K8sClient,
				&runner.Client.Set,
				runner.CoreSharedInformerFactory,
				runner.Factory,
				nil,
				false,
			)

			target := minioClusterFixture()
			target.Namespace = "default"
			target.Spec.Resources = tc.Resources
			target.Status.Phase = miniov1alpha1.ClusterPhaseRunning
			target.Status.Ready = true
			r := controller.newReconciler().(*minIOClusterReconciler)
			pod := r.pod(target, 1)
			pod.Spec.NodeName = "node1"
			pod.Spec.Containers[0].Resources = tc.PodResources
			pod.Status = &corev1.PodStatus{}
			k8sfactory.Ready(pod)
			svc := r.services(target)[0]
			svc.ResourceVersion = "1"
			svc.Spec.ClusterIP = "10.0.0.1"
			for i, p := range svc.Spec.Ports {
				svc.Spec.Ports[i].TargetPort = new(intstr.FromInt32(int32(p.Port)))
			}
			runner.RegisterFixture(r.pvc(target, 1), pod, svc, r.secret(target))

			err := runner.Reconcile(r, target)
			require.NoError(t, err)

			if !tc.Recreate {
				runner.AssertNoUnexpectedAction(t)
				return
			}
			runner.AssertDeleteAction(t, pod)
			runner.AssertCreateAction(t, pod)
			for _, v := range runner.Actions {
				if p, ok := v.Object.(*corev1.Pod); ok && v.Verb == controllertest.ActionCreate {
					require.NotNil(t, p.Spec.Containers[0].Resources)
					assert.Equal(t, tc.CreatedRequest, p.Spec.Containers[0].Resources.Requests)
				}
			}
		})
	}
}

func TestMinIOClusterController_ReconcileBucketPolicy(t *testing.T) {
	runner := controllertest.NewGenericTestRunner[*miniov1alpha1.MinIOCluster]()
	controller := NewMinIOClusterController(
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
		runner.CoreSharedInformerFactory,
		runner.Factory,
		nil,
		false,
	)
	mockTransport := httpmock.NewMockTransport()
	controller.transport = mockTransport
	mockTransport.RegisterRegexpResponder(http.MethodGet, regexp.MustCompile(`/bucket1/\?policy=$`), httpmock.NewStringResponder(http.StatusOK, ""))
	mockTransport.RegisterRegexpResponder(
		http.MethodGet,
		regexp.MustCompile(`/bucket1/\?location=$`),
		httpmock.NewStringResponder(http.StatusOK, `<?xml version="1.0" encoding="UTF-8"?>
<LocationConstraint>us-east-1</LocationConstraint>`),
	)
	mockTransport.RegisterRegexpResponder(http.MethodHead, regexp.MustCompile(`/bucket1/$`), httpmock.NewStringResponder(http.StatusOK, ""))
	mockTransport.RegisterRegexpResponder(http.MethodPut, regexp.MustCompile(`/bucket1/\?policy=$`), httpmock.NewStringResponder(http.StatusNoContent, ""))

	target := minioClusterFixture()
	target.Namespace = "default"
	target.Spec.Buckets = []miniov1alpha1.MinIOClusterBucket{{Name: "bucket1", Policy: miniov1alpha1.BucketPolicyReadOnly}}
	target.Status.Phase = miniov1alpha1.ClusterPhaseRunning
	target.Status.Ready = true
	r := controller.newReconciler().(*minIOClusterReconciler)
	pod := r.pod(target, 1)
	pod.Spec.NodeName = "node1"
	pod.Status = &corev1.PodStatus{}
	k8sfactory.Ready(pod)
	svc := r.services(target)[0]
	svc.ResourceVersion = "1"
	svc.Spec.ClusterIP = "10.0.0.1"
	for i, p := range svc.Spec.Ports {
		svc.Spec.Ports[i].TargetPort = new(intstr.FromInt32(int32(p.Port)))
	}
	runner.RegisterFixture(r.pvc(target, 1), pod, svc, r.secret(target))

	err := runner.Reconcile(r, target)
	require.NoError(t, err)

	assert.Equal(t, 1, mockTransport.GetCallCountInfo()[`PUT =~/bucket1/\?policy=$`])
}

func minioClusterFixture() *miniov1alpha1.MinIOCluster {
	return k8sfactory.MinIOClusterFactory(nil,
		k8sfactory.Name("test"),
		k8sfactory.Nodes(1),
		k8sfactory.TotalSize(10),
	)
}
