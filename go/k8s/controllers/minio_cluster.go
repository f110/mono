package controllers

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"net/http"
	"net/url"
	"reflect"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/minio/madmin-go/v3"
	"github.com/minio/minio-go/v7"
	"github.com/minio/minio-go/v7/pkg/credentials"
	"github.com/minio/minio-go/v7/pkg/policy"
	"go.f110.dev/kubeproto/go/apis/corev1"
	"go.f110.dev/kubeproto/go/apis/metav1"
	"go.f110.dev/kubeproto/go/k8sclient"
	"go.f110.dev/xerrors"
	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
	kerrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/resource"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/selection"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/cache"
	"k8s.io/client-go/tools/record"

	"go.f110.dev/mono/go/api/miniov1alpha1"
	"go.f110.dev/mono/go/enumerable"
	"go.f110.dev/mono/go/k8s/client"
	"go.f110.dev/mono/go/k8s/controllers/controllerutil"
	"go.f110.dev/mono/go/k8s/k8sfactory"
	"go.f110.dev/mono/go/k8s/portforward"
	"go.f110.dev/mono/go/stringsutil"
	"go.f110.dev/mono/go/vault"
)

const (
	minIOClusterControllerFinalizerName = "minio-cluster-controller.minio.f110.dev/finalizer"
	defaultMinIOClusterAdminUser        = "root"
)

type MinIOClusterController struct {
	*controllerutil.GenericControllerBase[*miniov1alpha1.MinIOCluster]

	coreClient    *k8sclient.Set
	vaultClient   *vault.Client
	mClient       *client.MinioV1alpha1
	podLister     *k8sclient.CoreV1PodLister
	pvcLister     *k8sclient.CoreV1PersistentVolumeClaimLister
	serviceLister *k8sclient.CoreV1ServiceLister
	secretLister  *k8sclient.CoreV1SecretLister

	transport         http.RoundTripper
	runOutsideCluster bool
}

func NewMinIOClusterController(
	coreClient *k8sclient.Set,
	k8sClient kubernetes.Interface,
	apiClient *client.Set,
	coreSharedInformerFactory *k8sclient.InformerFactory,
	factory *client.InformerFactory,
	vaultClient *vault.Client,
	runOutsideCluster bool,
) *MinIOClusterController {
	coreInformers := k8sclient.NewCoreV1Informer(coreSharedInformerFactory.Cache(), coreClient.CoreV1, metav1.NamespaceAll, 30*time.Second)
	serviceInformer := coreInformers.ServiceInformer()
	podInformer := coreInformers.PodInformer()
	pvcInformer := coreInformers.PersistentVolumeClaimInformer()
	secretInformer := coreInformers.SecretInformer()
	informers := client.NewMinioV1alpha1Informer(factory.Cache(), apiClient.MinioV1alpha1, metav1.NamespaceAll, 30*time.Second)
	mcInformer := informers.MinIOClusterInformer()
	mcLister := informers.MinIOClusterLister()

	c := &MinIOClusterController{
		runOutsideCluster: runOutsideCluster,
		coreClient:        coreClient,
		vaultClient:       vaultClient,
		mClient:           apiClient.MinioV1alpha1,
		podLister:         coreInformers.PodLister(),
		pvcLister:         coreInformers.PersistentVolumeClaimLister(),
		serviceLister:     coreInformers.ServiceLister(),
		secretLister:      coreInformers.SecretLister(),
	}
	c.GenericControllerBase = controllerutil.NewGenericControllerBase[*miniov1alpha1.MinIOCluster](
		"minio-cluster-controller",
		c.newReconciler,
		k8sClient,
		[]cache.SharedIndexInformer{mcInformer},
		[]cache.SharedIndexInformer{serviceInformer, podInformer, secretInformer, pvcInformer},
		[]string{minIOClusterControllerFinalizerName},
		mcLister.Get,
		apiClient.MinioV1alpha1.PatchMinIOCluster,
	)

	return c
}

func (c *MinIOClusterController) newReconciler() controllerutil.GenericReconciler[*miniov1alpha1.MinIOCluster] {
	return &minIOClusterReconciler{
		coreClient:        c.coreClient,
		vaultClient:       c.vaultClient,
		mClient:           c.mClient,
		podLister:         c.podLister,
		pvcLister:         c.pvcLister,
		serviceLister:     c.serviceLister,
		secretLister:      c.secretLister,
		transport:         c.transport,
		runOutsideCluster: c.runOutsideCluster,
		logger:            c.Log(),
		recorder:          c.EventRecorder(),
	}
}

type minIOClusterReconciler struct {
	coreClient    *k8sclient.Set
	vaultClient   *vault.Client
	mClient       *client.MinioV1alpha1
	podLister     *k8sclient.CoreV1PodLister
	pvcLister     *k8sclient.CoreV1PersistentVolumeClaimLister
	serviceLister *k8sclient.CoreV1ServiceLister
	secretLister  *k8sclient.CoreV1SecretLister

	logger            *slog.Logger
	recorder          record.EventRecorder
	transport         http.RoundTripper
	runOutsideCluster bool

	changed bool
}

var _ controllerutil.GenericReconciler[*miniov1alpha1.MinIOCluster] = (*minIOClusterReconciler)(nil)

func (m *minIOClusterReconciler) Reconcile(ctx context.Context, obj *miniov1alpha1.MinIOCluster) error {
	m.logger.Debug("Start reconciling MinIOCluster")
	if m.logger.Enabled(ctx, slog.LevelDebug) {
		defer m.logger.Debug("Finished reconciling MinIOCluster")
	}
	rCtx, err := m.newContext(ctx, obj)
	if err != nil {
		return err
	}

	for i := range rCtx.Obj.Spec.Nodes {
		var existPVC *corev1.PersistentVolumeClaim
		for _, v := range rCtx.pvc {
			if v.Name == fmt.Sprintf("%s-data-%d", rCtx.Obj.Name, i+1) {
				existPVC = v
				break
			}
		}
		if existPVC == nil {
			pvc := m.pvc(rCtx.Obj, i+1)
			m.changed = true
			controllerutil.InjectTraceContext(ctx, pvc)
			if _, err := m.coreClient.CoreV1.CreatePersistentVolumeClaim(ctx, pvc, metav1.CreateOptions{}); err != nil {
				return controllerutil.WrapRetryError(xerrors.WithStack(err))
			}
		}

		var existPod *corev1.Pod
		for _, v := range rCtx.pods {
			if v.Name == fmt.Sprintf("%s-%d", rCtx.Obj.Name, i+1) {
				existPod = v
				break
			}
		}
		pod := m.pod(rCtx.Obj, i+1)
		if existPod == nil {
			m.changed = true
			controllerutil.InjectTraceContext(ctx, pod)
			if _, err := m.coreClient.CoreV1.CreatePod(ctx, pod, metav1.CreateOptions{}); err != nil {
				return controllerutil.WrapRetryError(xerrors.WithStack(err))
			}
		} else if m.podChanged(existPod, pod) {
			m.changed = true
			if err := m.coreClient.CoreV1.DeletePod(ctx, existPod.Namespace, existPod.Name, metav1.DeleteOptions{}); err != nil {
				return controllerutil.WrapRetryError(xerrors.WithStack(err))
			}
			controllerutil.InjectTraceContext(ctx, pod)
			if _, err := m.coreClient.CoreV1.CreatePod(ctx, pod, metav1.CreateOptions{}); err != nil {
				return controllerutil.WrapRetryError(xerrors.WithStack(err))
			}
		}
	}

	svcs := m.services(rCtx.Obj)
	existSvc := make(map[string]*corev1.Service)
	for _, v := range rCtx.svcs {
		existSvc[v.Name] = v
	}
	for _, svc := range svcs {
		if oldSvc, ok := existSvc[svc.Name]; !ok {
			m.changed = true
			controllerutil.InjectTraceContext(ctx, svc)
			if _, err := m.coreClient.CoreV1.CreateService(ctx, svc, metav1.CreateOptions{}); err != nil {
				return controllerutil.WrapRetryError(xerrors.WithStack(err))
			}
		} else if m.serviceChanged(oldSvc, svc) {
			newSvc := oldSvc.DeepCopy()
			newSvc.Labels = svc.Labels
			newSvc.Spec.Selector = svc.Spec.Selector
			newSvc.Spec.PublishNotReadyAddresses = svc.Spec.PublishNotReadyAddresses
			newSvc.Spec.Ports = svc.Spec.Ports
			m.changed = true
			if _, err := m.coreClient.CoreV1.UpdateService(ctx, newSvc, metav1.UpdateOptions{}); err != nil {
				return controllerutil.WrapRetryError(xerrors.WithStack(err))
			}
		}
	}

	if rCtx.secret == nil {
		secret := m.secret(rCtx.Obj)
		m.changed = true
		controllerutil.InjectTraceContext(ctx, secret)
		if _, err := m.coreClient.CoreV1.CreateSecret(ctx, secret, metav1.CreateOptions{}); err != nil {
			return controllerutil.WrapRetryError(xerrors.WithStack(err))
		}
	}

	if m.changed {
		if err := m.reloadContext(rCtx); err != nil {
			return err
		}
	}
	if rCtx.Obj.Spec.Nodes == len(rCtx.pods) {
		ready := true
		for _, pod := range rCtx.pods {
			if pod.Status.Phase != corev1.PodPhaseRunning {
				ready = false
			}

			idx := enumerable.Index(pod.Status.Conditions, func(cond corev1.PodCondition) bool { return cond.Type == corev1.PodConditionTypeReady })
			if idx != -1 {
				if pod.Status.Conditions[idx].Status != corev1.ConditionStatusTrue {
					ready = false
				}
			} else {
				ready = false
			}
		}
		rCtx.Obj.Status.Ready = ready
	}
	rCtx.Obj.Status.Phase = rCtx.CurrentPhase()
	if rCtx.StatusChanged() {
		m.logger.Debug("Update MinIOCluster status", slog.String("name", rCtx.Obj.Name), slog.String("namespace", rCtx.Obj.Namespace), slog.Any("status", rCtx.Obj.Status))
		if _, err := m.mClient.UpdateStatusMinIOCluster(ctx, rCtx.Obj, metav1.UpdateOptions{}); err != nil {
			return controllerutil.WrapRetryError(xerrors.WithStack(err))
		}
	}

	if rCtx.Obj.Status.Phase == miniov1alpha1.ClusterPhaseRunning {
		if err := m.ensureBuckets(rCtx); err != nil {
			var uErr *url.Error
			if errors.As(err, &uErr) {
				if strings.Contains(uErr.Error(), "Connection closed") {
					m.logger.Info("The instance is not ready yet", slog.String("name", rCtx.Obj.Name), slog.String("namespace", rCtx.Obj.Namespace))
					return nil
				}
			}
			return err
		}

		if err := m.setupOIDC(rCtx); err != nil {
			var uErr *url.Error
			if errors.As(err, &uErr) {
				if strings.Contains(uErr.Error(), "Connection closed") {
					m.logger.Info("The instance is not ready yet", slog.String("name", rCtx.Obj.Name), slog.String("namespace", rCtx.Obj.Namespace))
					return nil
				}
			}
			return err
		}
	}
	return nil
}

func (m *minIOClusterReconciler) Finalize(ctx context.Context, obj *miniov1alpha1.MinIOCluster) error {
	m.logger.Debug("Start finalizing MinIOCluster")
	if m.logger.Enabled(ctx, slog.LevelDebug) {
		defer m.logger.Debug("Finished finalizing MinIOCluster")
	}
	rCtx, err := m.newContext(ctx, obj)
	if err != nil {
		return err
	}

	for _, p := range rCtx.pods {
		m.changed = true
		if err := m.coreClient.CoreV1.DeletePod(ctx, p.Namespace, p.Name, metav1.DeleteOptions{}); err != nil {
			return controllerutil.WrapRetryError(xerrors.WithStack(err))
		}
	}
	for _, pvc := range rCtx.pvc {
		m.changed = true
		if err := m.coreClient.CoreV1.DeletePersistentVolumeClaim(ctx, pvc.Namespace, pvc.Name, metav1.DeleteOptions{}); err != nil {
			return controllerutil.WrapRetryError(xerrors.WithStack(err))
		}
	}
	if rCtx.svcs != nil {
		m.changed = true
		for _, svc := range rCtx.svcs {
			if err := m.coreClient.CoreV1.DeleteService(ctx, svc.Namespace, svc.Name, metav1.DeleteOptions{}); err != nil {
				return controllerutil.WrapRetryError(xerrors.WithStack(err))
			}
		}
	}
	if rCtx.secret != nil {
		m.changed = true
		if err := m.coreClient.CoreV1.DeleteSecret(ctx, rCtx.secret.Namespace, rCtx.secret.Name, metav1.DeleteOptions{}); err != nil {
			return controllerutil.WrapRetryError(xerrors.WithStack(err))
		}
	}

	// Remove finalizer
	if m.changed {
		if err := m.reloadContext(rCtx); err != nil {
			return err
		}
	}
	if rCtx.NoResources() {
		rCtx.Obj.Finalizers = enumerable.Delete(rCtx.Obj.Finalizers, minIOClusterControllerFinalizerName)
		m.logger.Debug("Update MinIOCluster", slog.String("name", rCtx.Obj.Name), slog.String("namespace", rCtx.Obj.Namespace))
		_, err = m.mClient.UpdateMinIOCluster(ctx, rCtx.Obj, metav1.UpdateOptions{})
		if err != nil {
			return xerrors.WithStack(err)
		}
	}
	return nil
}

func (m *minIOClusterReconciler) ensureBuckets(ctx *reconcileContext) error {
	if len(ctx.Obj.Spec.Buckets) == 0 {
		return nil
	}

	instanceEndpoint := fmt.Sprintf("%s.%s.svc:9000", ctx.Obj.Name, ctx.Obj.Namespace)
	if m.runOutsideCluster {
		forwarder, port, err := portforward.PortForward(ctx, ctx.svcs[0], 9000, m.coreClient, m.podLister)
		if err != nil {
			return xerrors.WithStack(err)
		}
		defer forwarder.Close()
		instanceEndpoint = fmt.Sprintf("127.0.0.1:%d", port)
	}

	creds := credentials.NewStaticV4(defaultMinIOClusterAdminUser, string(ctx.secret.Data["password"]), "")
	transport := m.transport
	if transport == nil {
		t, err := minio.DefaultTransport(false)
		if err != nil {
			return xerrors.WithStack(err)
		}
		transport = otelhttp.NewTransport(t)
	}
	mc, err := minio.New(instanceEndpoint, &minio.Options{
		Creds:     creds,
		Secure:    false,
		Transport: transport,
	})
	if err != nil {
		return xerrors.WithStack(err)
	}
	for _, bucket := range ctx.Obj.Spec.Buckets {
		if exists, err := mc.BucketExists(ctx, bucket.Name); err != nil {
			return xerrors.WithStack(err)
		} else if !exists {
			m.logger.Info("Make bucket", slog.String("bucket", bucket.Name), slog.String("name", ctx.Obj.Name), slog.String("namespace", ctx.Obj.Namespace))
			if err := mc.MakeBucket(ctx, bucket.Name, minio.MakeBucketOptions{}); err != nil {
				return xerrors.WithStack(err)
			}
		}

		gotPolicyString, err := mc.GetBucketPolicy(ctx, bucket.Name)
		if err != nil {
			return xerrors.WithStack(err)
		}
		var currentPolicy *policy.BucketAccessPolicy
		if gotPolicyString != "" {
			cp := &policy.BucketAccessPolicy{}
			if err := json.Unmarshal([]byte(gotPolicyString), cp); err != nil {
				return xerrors.WithStack(err)
			}
			currentPolicy = cp
		}
		p := &policy.BucketAccessPolicy{
			Version: "2012-10-17",
		}
		switch bucket.Policy {
		case "", miniov1alpha1.BucketPolicyPrivate:
			if currentPolicy != nil {
				m.logger.Debug("Set bucket policy to private", slog.String("bucket", bucket.Name), slog.String("name", ctx.Obj.Name), slog.String("namespace", ctx.Obj.Namespace))
				if err := mc.SetBucketPolicy(ctx, bucket.Name, ""); err != nil {
					return xerrors.WithStack(err)
				}
			}
		case miniov1alpha1.BucketPolicyPublic:
			p.Statements = policy.SetPolicy(nil, policy.BucketPolicyReadWrite, bucket.Name, "*")
		case miniov1alpha1.BucketPolicyReadOnly:
			p.Statements = policy.SetPolicy(nil, policy.BucketPolicyReadOnly, bucket.Name, "*")
		}
		if len(p.Statements) > 0 && (currentPolicy == nil || !reflect.DeepEqual(p.Statements, currentPolicy.Statements)) {
			b, err := json.Marshal(p)
			if err != nil {
				return xerrors.WithStack(err)
			}
			m.logger.Debug("Set bucket policy", slog.String("bucket", bucket.Name), slog.String("name", ctx.Obj.Name), slog.String("namespace", ctx.Obj.Namespace))
			if err := mc.SetBucketPolicy(ctx, bucket.Name, string(b)); err != nil {
				return xerrors.WithStack(err)
			}
		}

		if bucket.CreateIndexFile {
			stat, err := mc.StatObject(ctx, bucket.Name, "index.html", minio.StatObjectOptions{})
			if err != nil {
				var mErr minio.ErrorResponse
				if errors.As(err, &mErr) {
					if mErr.Code != "NoSuchKey" {
						return xerrors.WithStack(err)
					}
					// NoSuchKey is not error
				} else {
					return xerrors.WithStack(err)
				}
			}
			if stat.Key == "" {
				m.logger.Debug("Create index file", slog.String("bucket", bucket.Name), slog.String("name", ctx.Obj.Name), slog.String("namespace", ctx.Obj.Namespace))
				if _, err := mc.PutObject(ctx, bucket.Name, "index.html", strings.NewReader(""), 0, minio.PutObjectOptions{}); err != nil {
					return xerrors.WithStack(err)
				}
			}
		}
	}

	return nil
}

func (m *minIOClusterReconciler) setupOIDC(ctx *reconcileContext) error {
	if ctx.Obj.Spec.IdentityProvider == nil {
		return nil
	}

	instanceEndpoint := fmt.Sprintf("%s.%s.svc:9000", ctx.Obj.Name, ctx.Obj.Namespace)
	if m.runOutsideCluster {
		forwarder, port, err := portforward.PortForward(ctx, ctx.svcs[0], 9000, m.coreClient, m.podLister)
		if err != nil {
			return xerrors.WithStack(err)
		}
		defer forwarder.Close()
		instanceEndpoint = fmt.Sprintf("127.0.0.1:%d", port)
	}

	creds := credentials.NewStaticV4(defaultMinIOClusterAdminUser, string(ctx.secret.Data["password"]), "")
	adminClient, err := madmin.NewWithOptions(instanceEndpoint, &madmin.Options{Creds: creds, Secure: false, Transport: otelhttp.NewTransport(madmin.DefaultTransport(false))})
	if err != nil {
		return xerrors.WithStack(err)
	}
	kv, err := adminClient.GetConfigKV(ctx, "identity_openid")
	if err != nil {
		return xerrors.WithStack(err)
	}
	var enabled bool
	for v := range bytes.SplitSeq(kv, []byte(" ")) {
		if bytes.HasPrefix(v, []byte("client_id=")) {
			if v[len(v)-1] != '=' {
				enabled = true
			}
			break
		}
	}
	if enabled {
		m.logger.Debug("Already set up OIDC", slog.String("name", ctx.Obj.Name), slog.String("namespace", ctx.Obj.Namespace))
		return nil
	}

	var clientSecret string
	if ctx.Obj.Spec.IdentityProvider.ClientSecret.Secret != nil {
		secret, err := m.secretLister.Get(ctx.Obj.Namespace, ctx.Obj.Spec.IdentityProvider.ClientSecret.Secret.Name)
		if err != nil {
			return xerrors.WithStack(err)
		}
		clientSecret = string(secret.Data[ctx.Obj.Spec.IdentityProvider.ClientSecret.Secret.Key])
	}
	if ctx.Obj.Spec.IdentityProvider.ClientSecret.Vault != nil {
		s, err := m.vaultClient.Get(ctx, ctx.Obj.Spec.IdentityProvider.ClientSecret.Vault.MountPath, ctx.Obj.Spec.IdentityProvider.ClientSecret.Vault.Path, ctx.Obj.Spec.IdentityProvider.ClientSecret.Vault.Key)
		if err != nil {
			return xerrors.WithStack(err)
		}
		clientSecret = s
	}

	input := []string{"identity_openid",
		"enabled=true",
		fmt.Sprintf("config_url=%s", ctx.Obj.Spec.IdentityProvider.DiscoveryUrl),
		fmt.Sprintf("client_id=%s", ctx.Obj.Spec.IdentityProvider.ClientId),
		fmt.Sprintf("client_secret=%s", clientSecret),
		"role_policy=consoleAdmin",
		fmt.Sprintf("scopes=%s", strings.Join(ctx.Obj.Spec.IdentityProvider.Scopes, ",")),
		fmt.Sprintf("redirect_uri=%s/oauth_callback", ctx.Obj.Spec.ExternalUrl),
	}
	m.logger.Debug("Setting up OIDC", slog.String("name", ctx.Obj.Name), slog.String("namespace", ctx.Obj.Namespace))
	_, err = adminClient.SetConfigKV(ctx, strings.Join(input, " "))
	if err != nil {
		return xerrors.WithStack(err)
	}

	m.logger.Info("Restart minio service", slog.String("name", ctx.Obj.Name), slog.String("namespace", ctx.Obj.Namespace))
	_, err = adminClient.ServiceAction(ctx, madmin.ServiceActionOpts{Action: madmin.ServiceActionRestart})
	if err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

func (m *minIOClusterReconciler) newContext(ctx context.Context, obj *miniov1alpha1.MinIOCluster) (*reconcileContext, error) {
	rCtx := &reconcileContext{Context: ctx, original: obj.DeepCopy(), Obj: obj}
	if err := m.reloadContext(rCtx); err != nil {
		return nil, err
	}
	return rCtx, nil
}

func (m *minIOClusterReconciler) reloadContext(ctx *reconcileContext) error {
	r, err := labels.NewRequirement(miniov1alpha1.LabelNameMinIOName, selection.Equals, []string{ctx.Obj.Name})
	if err != nil {
		return xerrors.WithStack(err)
	}
	pods, err := m.podLister.List(ctx.Obj.Namespace, labels.NewSelector().Add(*r))
	if err != nil {
		return xerrors.WithStack(err)
	}
	owned := make([]*corev1.Pod, 0)
	for _, v := range pods {
		if len(v.OwnerReferences) == 0 {
			continue
		}
		if !v.DeletionTimestamp.IsZero() {
			continue
		}
		for _, ref := range v.OwnerReferences {
			if ref.UID == ctx.Obj.UID {
				owned = append(owned, v.DeepCopy())
				break
			}
		}
	}
	sort.Slice(owned, func(i, j int) bool { return owned[i].Name < owned[j].Name })
	ctx.pods = owned

	p, err := m.pvcLister.List(ctx.Obj.Namespace, labels.NewSelector().Add(*r))
	if err != nil {
		return xerrors.WithStack(err)
	}
	pvcs := make([]*corev1.PersistentVolumeClaim, 0)
	for _, pvc := range p {
		if len(pvc.OwnerReferences) == 0 {
			continue
		}
		if !pvc.DeletionTimestamp.IsZero() {
			continue
		}
		for _, ref := range pvc.OwnerReferences {
			if ref.UID == ctx.Obj.UID {
				pvcs = append(pvcs, pvc)
				break
			}
		}
	}
	ctx.pvc = pvcs

	svc, err := m.serviceLister.Get(ctx.Obj.Namespace, ctx.Obj.Name)
	if err != nil && !kerrors.IsNotFound(err) {
		return xerrors.WithStack(err)
	} else if svc != nil {
		ctx.svcs = []*corev1.Service{svc}
	} else {
		ctx.svcs = nil
	}
	if ctx.Obj.Spec.Nodes > 1 {
		svc, err = m.serviceLister.Get(ctx.Obj.Namespace, fmt.Sprintf("%s-hl", ctx.Obj.Name))
		if err != nil && !kerrors.IsNotFound(err) {
			return xerrors.WithStack(err)
		} else if svc != nil {
			ctx.svcs = append(ctx.svcs, svc)
		}
	}

	secret, err := m.secretLister.Get(ctx.Obj.Namespace, ctx.Obj.Name)
	if err != nil && !kerrors.IsNotFound(err) {
		return xerrors.WithStack(err)
	}
	ctx.secret = secret

	m.changed = false
	return nil
}

func (m *minIOClusterReconciler) pods(obj *miniov1alpha1.MinIOCluster) []*corev1.Pod {
	pods := make([]*corev1.Pod, 0)
	for i := range obj.Spec.Nodes {
		pods = append(pods, m.pod(obj, i+1))
	}

	return pods
}

func (m *minIOClusterReconciler) pod(obj *miniov1alpha1.MinIOCluster, index int) *corev1.Pod {
	dataVolumeSource := k8sfactory.NewPersistentVolumeClaimVolumeSource("data", "/data", fmt.Sprintf("%s-data-%d", obj.Name, index))
	container := k8sfactory.ContainerFactory(nil,
		k8sfactory.Name("minio"),
		k8sfactory.Image(obj.Spec.Image, nil),
		k8sfactory.Args("server", "--address=:9000", "--console-address=:8080", dataVolumeSource.Mount.MountPath),
		k8sfactory.EnvVar("MINIO_BROWSER_LOGIN_ANIMATION", "off"),
		k8sfactory.EnvVar("MINIO_BROWSER", "on"),
		k8sfactory.EnvVar("MINIO_ROOT_USER", defaultMinIOClusterAdminUser),
		k8sfactory.EnvVar("MINIO_PROMETHEUS_AUTH_TYPE", "public"),
		k8sfactory.EnvFromSecret("MINIO_ROOT_PASSWORD", obj.Name, "password"),
		k8sfactory.Volume(dataVolumeSource),
		k8sfactory.Port("api", corev1.ProtocolTCP, 9000),
		k8sfactory.Port("http", corev1.ProtocolTCP, 8080),
		k8sfactory.LivenessProbe(
			k8sfactory.ProbeFactory(nil,
				k8sfactory.ProbeHandler(k8sfactory.HTTPProbe(9000, "/minio/health/live")),
			),
		),
		k8sfactory.ReadinessProbe(
			k8sfactory.ProbeFactory(nil,
				k8sfactory.ProbeHandler(k8sfactory.HTTPProbe(9000, "/minio/health/ready")),
			),
		),
	)
	if obj.Spec.Resources != nil {
		container.Resources = obj.Spec.Resources.DeepCopy()
	}
	pod := k8sfactory.PodFactory(nil,
		k8sfactory.Namef("%s-%d", obj.Name, index),
		k8sfactory.Namespace(obj.Namespace),
		k8sfactory.Label(miniov1alpha1.LabelNameMinIOName, obj.Name),
		k8sfactory.Volume(dataVolumeSource),
		k8sfactory.ControlledBy(obj, client.Scheme),
	)

	// HA mode
	if obj.Spec.Nodes > 1 {
		subdomain := fmt.Sprintf("%s-hl", obj.Name)
		pod = k8sfactory.PodFactory(pod,
			k8sfactory.Subdomain(subdomain),
			k8sfactory.Hostname(pod.Name),
			k8sfactory.PreferredInterPodAntiAffinity(
				100,
				k8sfactory.MatchExpression(metav1.LabelSelectorRequirement{
					Key:      miniov1alpha1.LabelNameMinIOName,
					Operator: metav1.LabelSelectorOperatorIn,
					Values:   []string{obj.Name},
				}),
				"kubernetes.io/hostname",
			),
		)
		container = k8sfactory.ContainerFactory(container,
			k8sfactory.EnvVar("MINIO_VOLUMES", fmt.Sprintf("http://%s-{1...%d}.%s.%s.svc:9000/data", obj.Name, obj.Spec.Nodes, subdomain, obj.Namespace)),
			k8sfactory.LivenessProbe(
				k8sfactory.ProbeFactory(nil,
					k8sfactory.ProbeHandler(k8sfactory.HTTPProbe(9000, "/minio/health/live")),
					k8sfactory.InitialDelay(60),
				),
			),
			k8sfactory.ReadinessProbe(
				k8sfactory.ProbeFactory(nil,
					k8sfactory.ProbeHandler(k8sfactory.HTTPProbe(9000, "/minio/health/ready")),
					k8sfactory.InitialDelay(60),
				),
			),
		)
	}

	return k8sfactory.PodFactory(pod, k8sfactory.Container(container))
}

func (m *minIOClusterReconciler) pvc(obj *miniov1alpha1.MinIOCluster, index int) *corev1.PersistentVolumeClaim {
	nodeSize := obj.Spec.TotalSize / obj.Spec.Nodes
	pvc := k8sfactory.PersistentVolumeClaimFactory(nil,
		k8sfactory.Namef("%s-data-%d", obj.Name, index),
		k8sfactory.Namespace(obj.Namespace),
		k8sfactory.Labels(map[string]string{miniov1alpha1.LabelNameMinIOName: obj.Name}),
		k8sfactory.Requests(map[string]resource.Quantity{
			string(corev1.ResourceNameStorage): resource.MustParse(fmt.Sprintf("%dGi", nodeSize)),
		}),
		k8sfactory.AccessModes(corev1.PersistentVolumeAccessModeReadWriteOnce),
		k8sfactory.ControlledBy(obj, client.Scheme),
	)
	if obj.Spec.StorageClassName != "" {
		pvc = k8sfactory.PersistentVolumeClaimFactory(pvc, k8sfactory.StorageClassName(obj.Spec.StorageClassName))
	}
	return pvc
}

func (m *minIOClusterReconciler) secret(obj *miniov1alpha1.MinIOCluster) *corev1.Secret {
	return k8sfactory.SecretFactory(nil,
		k8sfactory.Name(obj.Name),
		k8sfactory.Namespace(obj.Namespace),
		k8sfactory.Labels(map[string]string{miniov1alpha1.LabelNameMinIOName: obj.Name}),
		k8sfactory.Data("password", []byte(stringsutil.RandomString(32))),
		k8sfactory.ControlledBy(obj, client.Scheme),
	)
}

func (m *minIOClusterReconciler) services(obj *miniov1alpha1.MinIOCluster) []*corev1.Service {
	services := make([]*corev1.Service, 1)
	services[0] = k8sfactory.ServiceFactory(nil,
		k8sfactory.Name(obj.Name),
		k8sfactory.Namespace(obj.Namespace),
		k8sfactory.Labels(map[string]string{miniov1alpha1.LabelNameMinIOName: obj.Name}),
		k8sfactory.Port("api", corev1.ProtocolTCP, 9000),
		k8sfactory.Port("http", corev1.ProtocolTCP, 8080),
		k8sfactory.Selector(miniov1alpha1.LabelNameMinIOName, obj.Name),
		k8sfactory.ControlledBy(obj, client.Scheme),
	)

	// HA mode
	if obj.Spec.Nodes > 1 {
		s := k8sfactory.ServiceFactory(nil,
			k8sfactory.Namef("%s-hl", obj.Name),
			k8sfactory.Namespace(obj.Namespace),
			k8sfactory.Labels(map[string]string{miniov1alpha1.LabelNameMinIOName: obj.Name}),
			k8sfactory.Selector(miniov1alpha1.LabelNameMinIOName, obj.Name),
			k8sfactory.ClusterIP,
			k8sfactory.IPNone,
			k8sfactory.PublishNotReadyAddresses,
			k8sfactory.Port("api", corev1.ProtocolTCP, 9000),
			k8sfactory.ControlledBy(obj, client.Scheme),
		)
		services = append(services, s)
	}
	return services
}

// podChanged reports whether the fields of the Pod managed by the controller differ between current and desired.
// The requests of the desired container are defaulted to the limits in the same way as the API server.
func (*minIOClusterReconciler) podChanged(current, desired *corev1.Pod) bool {
	quantityEqual := func(a, b resource.Quantity) bool { return a.Equal(b) }
	return !reflect.DeepEqual(current.Labels, desired.Labels) ||
		current.Spec.Subdomain != desired.Spec.Subdomain ||
		current.Spec.Hostname != desired.Spec.Hostname ||
		!reflect.DeepEqual(current.Spec.Affinity, desired.Spec.Affinity) ||
		!slices.EqualFunc(current.Spec.Containers, desired.Spec.Containers, func(a, b corev1.Container) bool {
			var currentResources, desiredResources corev1.ResourceRequirements
			if a.Resources != nil {
				currentResources = *a.Resources
			}
			if b.Resources != nil {
				desiredResources = *b.Resources
			}
			desiredRequests := make(map[string]resource.Quantity)
			maps.Copy(desiredRequests, desiredResources.Limits)
			maps.Copy(desiredRequests, desiredResources.Requests)
			return a.Name == b.Name && a.Image == b.Image && slices.Equal(a.Args, b.Args) && reflect.DeepEqual(a.Env, b.Env) &&
				maps.EqualFunc(currentResources.Limits, desiredResources.Limits, quantityEqual) &&
				maps.EqualFunc(currentResources.Requests, desiredRequests, quantityEqual)
		})
}

// serviceChanged reports whether the fields of the Service managed by the controller differ between current and desired.
func (*minIOClusterReconciler) serviceChanged(current, desired *corev1.Service) bool {
	return !reflect.DeepEqual(current.Labels, desired.Labels) ||
		!reflect.DeepEqual(current.Spec.Selector, desired.Spec.Selector) ||
		current.Spec.PublishNotReadyAddresses != desired.Spec.PublishNotReadyAddresses ||
		!slices.EqualFunc(current.Spec.Ports, desired.Spec.Ports, func(a, b corev1.ServicePort) bool {
			return a.Name == b.Name && a.Protocol == b.Protocol && a.Port == b.Port
		})
}

type reconcileContext struct {
	context.Context

	Obj *miniov1alpha1.MinIOCluster

	original *miniov1alpha1.MinIOCluster

	pods   []*corev1.Pod
	pvc    []*corev1.PersistentVolumeClaim
	svcs   []*corev1.Service
	secret *corev1.Secret
}

func (c *reconcileContext) NoResources() bool {
	return len(c.pods) == 0 && len(c.pvc) == 0 && len(c.svcs) == 0 && c.secret == nil
}

func (c *reconcileContext) StatusChanged() bool {
	return !reflect.DeepEqual(c.original.Status, c.Obj.Status)
}

func (c *reconcileContext) CurrentPhase() miniov1alpha1.ClusterPhase {
	if c.Obj.Spec.Nodes != len(c.pods) {
		return miniov1alpha1.ClusterPhaseCreating
	}

	for _, pod := range c.pods {
		if pod.Status.Phase != corev1.PodPhaseRunning {
			return miniov1alpha1.ClusterPhaseCreating
		}
		for _, v := range pod.Status.Conditions {
			if v.Type == corev1.PodConditionTypeReady {
				if v.Status != corev1.ConditionStatusTrue {
					return miniov1alpha1.ClusterPhaseCreating
				}
			}
		}
	}

	return miniov1alpha1.ClusterPhaseRunning
}
