package controllers

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/go-sql-driver/mysql"
	"go.f110.dev/kubeproto/go/apis/metav1"
	"go.f110.dev/kubeproto/go/k8sclient"
	"go.f110.dev/xerrors"
	admissionv1 "k8s.io/api/admission/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/cache"

	"go.f110.dev/mono/go/api/mysqlv1alpha1"
	"go.f110.dev/mono/go/enumerable"
	"go.f110.dev/mono/go/k8s/client"
	"go.f110.dev/mono/go/k8s/controllers/controllerutil"
)

const (
	mysqlDatabaseControllerFinalizerName = "mysql-database-controller.mysql.f110.dev/finalizer"
	mysqlDefaultPort                     = 3306
	mysqlErrorNonexistingGrant           = 1141
)

// mysqlDatabasePrivileges is the list of the privileges which can be granted on the database.
var mysqlDatabasePrivileges = []string{
	"ALL PRIVILEGES",
	"ALTER",
	"ALTER ROUTINE",
	"CREATE",
	"CREATE ROUTINE",
	"CREATE TEMPORARY TABLES",
	"CREATE VIEW",
	"DELETE",
	"DELETE HISTORY",
	"DROP",
	"EVENT",
	"EXECUTE",
	"INDEX",
	"INSERT",
	"LOCK TABLES",
	"REFERENCES",
	"SELECT",
	"SHOW VIEW",
	"TRIGGER",
	"UPDATE",
}

type MySQLDatabaseController struct {
	*controllerutil.GenericControllerBase[*mysqlv1alpha1.Database]

	client       *client.MysqlV1alpha1
	secretLister *k8sclient.CoreV1SecretLister
	connect      func(addr, password string) (sqlExecutor, error)
}

func NewMySQLDatabaseController(
	coreClient *k8sclient.Set,
	k8sClient kubernetes.Interface,
	apiClient *client.Set,
	coreSharedInformerFactory *k8sclient.InformerFactory,
	factory *client.InformerFactory,
) *MySQLDatabaseController {
	return newMySQLDatabaseController(coreClient, k8sClient, apiClient, coreSharedInformerFactory, factory, connectMySQL)
}

func newMySQLDatabaseController(
	coreClient *k8sclient.Set,
	k8sClient kubernetes.Interface,
	apiClient *client.Set,
	coreSharedInformerFactory *k8sclient.InformerFactory,
	factory *client.InformerFactory,
	connect func(addr, password string) (sqlExecutor, error),
) *MySQLDatabaseController {
	coreInformers := k8sclient.NewCoreV1Informer(coreSharedInformerFactory.Cache(), coreClient.CoreV1, metav1.NamespaceAll, 30*time.Second)
	mysqlInformers := client.NewMysqlV1alpha1Informer(factory.Cache(), apiClient.MysqlV1alpha1, metav1.NamespaceAll, 30*time.Second)

	c := &MySQLDatabaseController{
		client:       apiClient.MysqlV1alpha1,
		secretLister: coreInformers.SecretLister(),
		connect:      connect,
	}
	c.GenericControllerBase = controllerutil.NewGenericControllerBase[*mysqlv1alpha1.Database](
		"mysql-database-controller",
		c.newReconciler,
		k8sClient,
		[]cache.SharedIndexInformer{mysqlInformers.DatabaseInformer()},
		[]cache.SharedIndexInformer{coreInformers.SecretInformer()},
		[]string{mysqlDatabaseControllerFinalizerName},
		mysqlInformers.DatabaseLister().Get,
		apiClient.MysqlV1alpha1.PatchDatabase,
	)
	return c
}

func (c *MySQLDatabaseController) newReconciler() controllerutil.GenericReconciler[*mysqlv1alpha1.Database] {
	return &mysqlDatabaseReconciler{client: c.client, secretLister: c.secretLister, connect: c.connect}
}

// ValidateDatabase denies the change of the name of the database and the privileges which can't be granted on the database.
func ValidateDatabase(req *admissionv1.AdmissionRequest) error {
	if req.SubResource != "" {
		return nil
	}

	obj := &mysqlv1alpha1.Database{}
	if err := json.Unmarshal(req.Object.Raw, obj); err != nil {
		return xerrors.WithStack(err)
	}
	if err := validateGrants(obj.Spec.Database.Grants); err != nil {
		return err
	}
	if req.Operation != admissionv1.Update {
		return nil
	}

	old := &mysqlv1alpha1.Database{}
	if err := json.Unmarshal(req.OldObject.Raw, old); err != nil {
		return xerrors.WithStack(err)
	}
	if obj.Spec.Database.Name != old.Spec.Database.Name {
		return xerrors.Define("the name of the database can't be changed").WithStack()
	}
	return nil
}

type mysqlDatabaseReconciler struct {
	client       *client.MysqlV1alpha1
	secretLister *k8sclient.CoreV1SecretLister
	connect      func(addr, password string) (sqlExecutor, error)
}

var _ controllerutil.GenericReconciler[*mysqlv1alpha1.Database] = (*mysqlDatabaseReconciler)(nil)

func (r *mysqlDatabaseReconciler) Reconcile(ctx context.Context, obj *mysqlv1alpha1.Database) error {
	if obj.Status.Phase == mysqlv1alpha1.DatabasePhaseReady && obj.Status.ObservedGeneration == obj.Generation {
		return nil
	}

	updated := obj.DeepCopy()
	updated.Status.ObservedGeneration = obj.Generation
	grants, err := r.apply(ctx, obj)
	updated.Status.Grants = grants
	if err != nil {
		updated.Status.Phase = mysqlv1alpha1.DatabasePhaseFailed
		updated.Status.Message = err.Error()
	} else {
		updated.Status.Phase = mysqlv1alpha1.DatabasePhaseReady
		updated.Status.Message = ""
	}
	if !reflect.DeepEqual(updated.Status, obj.Status) {
		if _, err := r.client.UpdateStatusDatabase(ctx, updated, metav1.UpdateOptions{}); err != nil {
			return controllerutil.WrapRetryError(xerrors.WithStack(err))
		}
	}
	if err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

func (r *mysqlDatabaseReconciler) Finalize(ctx context.Context, obj *mysqlv1alpha1.Database) error {
	if obj.Spec.FinalizePolicy == mysqlv1alpha1.FinalizePolicyDelete {
		db, err := r.open(obj)
		if err != nil {
			return err
		}
		defer db.Close()

		for _, g := range obj.Status.Grants {
			if err := revoke(ctx, db, obj.Spec.Database.Name, g); err != nil {
				return err
			}
		}
		controllerutil.MarkChanged(ctx)
		if _, err := db.ExecContext(ctx, "DROP DATABASE IF EXISTS "+quoteIdentifier(obj.Spec.Database.Name)); err != nil {
			return xerrors.WithStack(err)
		}
	}

	obj.Finalizers = enumerable.Delete(obj.Finalizers, mysqlDatabaseControllerFinalizerName)
	if _, err := r.client.UpdateDatabase(ctx, obj, metav1.UpdateOptions{}); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

// apply creates the database and makes the grants which the controller applied match the spec.
// It returns the grants which have been applied even if it fails in the middle.
func (r *mysqlDatabaseReconciler) apply(ctx context.Context, obj *mysqlv1alpha1.Database) ([]mysqlv1alpha1.Grant, error) {
	applied := obj.Status.Grants
	if err := validateGrants(obj.Spec.Database.Grants); err != nil {
		return applied, err
	}
	db, err := r.open(obj)
	if err != nil {
		return applied, err
	}
	defer db.Close()

	name := obj.Spec.Database.Name
	controllerutil.MarkChanged(ctx)
	if _, err := db.ExecContext(ctx, "CREATE DATABASE IF NOT EXISTS "+quoteIdentifier(name)); err != nil {
		return applied, xerrors.WithStack(err)
	}

	for _, g := range obj.Status.Grants {
		var desired []string
		if i := slices.IndexFunc(obj.Spec.Database.Grants, func(v mysqlv1alpha1.Grant) bool { return v.User == g.User }); i >= 0 {
			desired = obj.Spec.Database.Grants[i].Privileges
		}
		removed := slices.DeleteFunc(slices.Clone(g.Privileges), func(p string) bool { return slices.Contains(desired, p) })
		if len(removed) == 0 {
			continue
		}
		if err := revoke(ctx, db, name, mysqlv1alpha1.Grant{User: g.User, Privileges: removed}); err != nil {
			return applied, err
		}
		applied = setGrant(applied, g.User, slices.DeleteFunc(slices.Clone(g.Privileges), func(p string) bool { return slices.Contains(removed, p) }))
	}

	for _, g := range obj.Spec.Database.Grants {
		if len(g.Privileges) == 0 {
			continue
		}
		query := fmt.Sprintf("GRANT %s ON %s.* TO ?@'%%'", strings.Join(g.Privileges, ", "), quoteGrantDatabase(name))
		controllerutil.MarkChanged(ctx)
		if _, err := db.ExecContext(ctx, query, g.User); err != nil {
			return applied, xerrors.WithStack(err)
		}
		applied = setGrant(applied, g.User, g.Privileges)
	}
	return applied, nil
}

func (r *mysqlDatabaseReconciler) open(obj *mysqlv1alpha1.Database) (sqlExecutor, error) {
	ref := obj.Spec.Server.AdminPassword
	secret, err := r.secretLister.Get(obj.Namespace, ref.Name)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	password, ok := secret.Data[ref.Key]
	if !ok {
		return nil, xerrors.Definef("the key %s is not found in the secret %s", ref.Key, ref.Name).WithStack()
	}

	port := obj.Spec.Server.Port
	if port == 0 {
		port = mysqlDefaultPort
	}
	db, err := r.connect(fmt.Sprintf("%s.%s.svc:%d", obj.Spec.Server.Service, obj.Namespace, port), string(password))
	if err != nil {
		return nil, err
	}
	return db, nil
}

type sqlExecutor interface {
	ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error)
	Close() error
}

func connectMySQL(addr, password string) (sqlExecutor, error) {
	cfg := mysql.NewConfig()
	cfg.User = "root"
	cfg.Passwd = password
	cfg.Net = "tcp"
	cfg.Addr = addr
	cfg.Timeout = 10 * time.Second
	cfg.InterpolateParams = true
	db, err := sql.Open("mysql", cfg.FormatDSN())
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	return db, nil
}

func validateGrants(grants []mysqlv1alpha1.Grant) error {
	for _, g := range grants {
		for _, p := range g.Privileges {
			if !slices.Contains(mysqlDatabasePrivileges, p) {
				return xerrors.Definef("%s can't be granted on the database", p).WithStack()
			}
		}
	}
	return nil
}

func revoke(ctx context.Context, db sqlExecutor, database string, g mysqlv1alpha1.Grant) error {
	query := fmt.Sprintf("REVOKE %s ON %s.* FROM ?@'%%'", strings.Join(g.Privileges, ", "), quoteGrantDatabase(database))
	controllerutil.MarkChanged(ctx)
	_, err := db.ExecContext(ctx, query, g.User)
	var mysqlErr *mysql.MySQLError
	if errors.As(err, &mysqlErr) && mysqlErr.Number == mysqlErrorNonexistingGrant {
		return nil
	}
	if err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

// setGrant replaces the privileges of the user. The user is removed when the privileges are empty.
func setGrant(grants []mysqlv1alpha1.Grant, user string, privileges []string) []mysqlv1alpha1.Grant {
	grants = slices.DeleteFunc(slices.Clone(grants), func(v mysqlv1alpha1.Grant) bool { return v.User == user })
	if len(privileges) == 0 {
		if len(grants) == 0 {
			return nil
		}
		return grants
	}
	return append(grants, mysqlv1alpha1.Grant{User: user, Privileges: slices.Clone(privileges)})
}

func quoteIdentifier(v string) string {
	return "`" + strings.ReplaceAll(v, "`", "``") + "`"
}

// quoteGrantDatabase quotes the name of the database in GRANT and REVOKE.
// The wildcards are escaped because they are the pattern in GRANT and REVOKE.
func quoteGrantDatabase(v string) string {
	v = strings.ReplaceAll(v, `\`, `\\`)
	v = strings.ReplaceAll(v, "_", `\_`)
	v = strings.ReplaceAll(v, "%", `\%`)
	return quoteIdentifier(v)
}
