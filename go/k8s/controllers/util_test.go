package controllers

import (
	"context"
	"net/http"
	"testing"

	"github.com/jarcoal/httpmock"
	miniocontrollerv1beta1 "github.com/minio/minio-operator/pkg/apis/miniocontroller/v1beta1"
	"github.com/stretchr/testify/require"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"go.f110.dev/mono/go/api/consulv1alpha1"
	"go.f110.dev/mono/go/api/grafanav1alpha1"
	"go.f110.dev/mono/go/api/harborv1alpha1"
	"go.f110.dev/mono/go/api/miniov1alpha1"
	"go.f110.dev/mono/go/k8s/controllers/controllertest"
	"go.f110.dev/mono/go/k8s/k8sfactory"
	"go.f110.dev/mono/go/vault"
)

func newRunner() *controllertest.GenericTestRunner[*miniov1alpha1.MinIOBucket] {
	runner := controllertest.NewGenericTestRunner[*miniov1alpha1.MinIOBucket]()
	runner.K8sClient.Resources = append(
		runner.K8sClient.Resources, &metav1.APIResourceList{
			GroupVersion: miniocontrollerv1beta1.SchemeGroupVersion.String(),
			APIResources: []metav1.APIResource{
				{Kind: "MinIOInstance"},
			},
		},
	)

	return runner
}

func newMinIOBucketController(t *testing.T, runner *controllertest.GenericTestRunner[*miniov1alpha1.MinIOBucket]) *MinIOBucketController {
	controller, err := NewMinIOBucketController(
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
		&runner.ThirdPartyClient.Set,
		runner.CoreSharedInformerFactory,
		runner.Factory,
		runner.ThirdPartyInformerFactory,
		false,
	)
	require.NoError(t, err)

	return controller
}

func newMinIOUserController(t *testing.T, runner *controllertest.GenericTestRunner[*miniov1alpha1.MinIOUser]) (*MinIOUserController, *httpmock.MockTransport) {
	tr := httpmock.NewMockTransport()
	vaultClient, err := vault.NewClient("http://localhost:8300", "", vault.HttpClient(&http.Client{Transport: tr}))
	require.NoError(t, err)

	controller, err := NewMinIOUserController(
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
		&runner.ThirdPartyClient.Set,
		runner.CoreSharedInformerFactory,
		runner.Factory,
		runner.ThirdPartyInformerFactory,
		vaultClient,
		false,
	)
	require.NoError(t, err)

	controller.transport = tr
	return controller, tr
}

func newConsulBackupController(t *testing.T) (*controllertest.GenericTestRunner[*consulv1alpha1.ConsulBackup], *ConsulBackupController) {
	runner := controllertest.NewGenericTestRunner[*consulv1alpha1.ConsulBackup]()
	controller, err := NewConsulBackupController(
		runner.CoreSharedInformerFactory,
		runner.Factory,
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
		false,
	)
	require.NoError(t, err)

	return runner, controller
}

func newGrafanaUserController(t *testing.T) (*controllertest.GenericTestRunner[*grafanav1alpha1.Grafana], *GrafanaController) {
	runner := controllertest.NewGenericTestRunner[*grafanav1alpha1.Grafana]()
	controller, err := NewGrafanaController(
		runner.CoreSharedInformerFactory,
		runner.Factory,
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
	)
	require.NoError(t, err)

	return runner, controller
}

func newHarborProjectController(t *testing.T) (*controllertest.GenericTestRunner[*harborv1alpha1.HarborProject], *HarborProjectController) {
	runner := controllertest.NewGenericTestRunner[*harborv1alpha1.HarborProject]()
	secret := k8sfactory.SecretFactory(nil,
		k8sfactory.Name("admin"),
		k8sfactory.DefaultNamespace,
		k8sfactory.Data("HARBOR_ADMIN_PASSWORD", []byte("password")),
	)
	service := k8sfactory.ServiceFactory(nil,
		k8sfactory.Name("test"),
		k8sfactory.DefaultNamespace,
	)
	configMap := k8sfactory.ConfigMapFactory(nil,
		k8sfactory.Name("config"),
		k8sfactory.DefaultNamespace,
		k8sfactory.Data("EXT_ENDPOINT", []byte("http://test-registry.f110.dev")),
	)
	runner.RegisterFixture(secret, service, configMap)
	controller, err := NewHarborProjectController(
		context.Background(),
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
		runner.Factory,
		metav1.NamespaceDefault,
		service.Name,
		secret.Name,
		configMap.Name,
		false,
	)
	require.NoError(t, err)

	return runner, controller
}

func newHarborRobotAccountController(t *testing.T) (*controllertest.GenericTestRunner[*harborv1alpha1.HarborRobotAccount], *HarborRobotAccountController) {
	runner := controllertest.NewGenericTestRunner[*harborv1alpha1.HarborRobotAccount]()
	secret := k8sfactory.SecretFactory(nil,
		k8sfactory.Name("admin"),
		k8sfactory.DefaultNamespace,
		k8sfactory.Data("HARBOR_ADMIN_PASSWORD", []byte("password")),
	)
	service := k8sfactory.ServiceFactory(nil,
		k8sfactory.Name("test"),
		k8sfactory.DefaultNamespace,
	)
	runner.RegisterFixture(secret, service)
	controller, err := NewHarborRobotAccountController(
		context.Background(),
		&runner.CoreClient.Set,
		runner.K8sClient,
		&runner.Client.Set,
		nil,
		runner.Factory,
		metav1.NamespaceDefault,
		service.Name,
		secret.Name,
		false,
	)
	require.NoError(t, err)

	return runner, controller
}
