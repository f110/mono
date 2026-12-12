package controllers

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/go-sql-driver/mysql"
	"go.f110.dev/kubeproto/go/apis/corev1"
	"go.f110.dev/kubeproto/go/apis/metav1"
	admissionv1 "k8s.io/api/admission/v1"
	"k8s.io/apimachinery/pkg/runtime"

	"go.f110.dev/mono/go/api/mysqlv1alpha1"
	"go.f110.dev/mono/go/k8s/controllers/controllertest"
	"go.f110.dev/mono/go/k8s/k8sfactory"
	"go.f110.dev/mono/go/testing/assertion"
)

func TestMySQLDatabaseController(t *testing.T) {
	newTarget := func(traits ...k8sfactory.Trait) *mysqlv1alpha1.Database {
		base := k8sfactory.DatabaseFactory(nil, k8sfactory.Name("git-data"), k8sfactory.DefaultNamespace, k8sfactory.Generation(1))
		base.Spec = mysqlv1alpha1.DatabaseSpec{
			Server: mysqlv1alpha1.Server{
				Service:       "mysql",
				AdminPassword: corev1.SecretKeySelector{LocalObjectReference: corev1.LocalObjectReference{Name: "mysql"}, Key: "root-password"},
			},
			Database: mysqlv1alpha1.DatabaseConfig{
				Name:   "git_data",
				Grants: []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"ALL PRIVILEGES"}}},
			},
		}
		return k8sfactory.DatabaseFactory(base, traits...)
	}
	status := func(s mysqlv1alpha1.DatabaseStatus) k8sfactory.Trait {
		return func(object any) {
			object.(*mysqlv1alpha1.Database).Status = s
		}
	}
	grants := func(g ...mysqlv1alpha1.Grant) k8sfactory.Trait {
		return func(object any) {
			object.(*mysqlv1alpha1.Database).Spec.Database.Grants = g
		}
	}
	setup := func(t *testing.T, db *fakeSQLExecutor) (*controllertest.GenericTestRunner[*mysqlv1alpha1.Database], *MySQLDatabaseController) {
		runner := controllertest.NewGenericTestRunner[*mysqlv1alpha1.Database]()
		controller := newMySQLDatabaseController(
			&runner.CoreClient.Set,
			runner.K8sClient,
			&runner.Client.Set,
			runner.CoreSharedInformerFactory,
			runner.Factory,
			func(addr, password string) (sqlExecutor, error) {
				assertion.Equal(t, addr, "mysql.default.svc:3306")
				assertion.Equal(t, password, "rootpw")
				return db, nil
			},
		)
		runner.RegisterFixture(k8sfactory.SecretFactory(nil, k8sfactory.Name("mysql"), k8sfactory.DefaultNamespace, k8sfactory.Data("root-password", []byte("rootpw"))))
		return runner, controller
	}
	getStatus := func(t *testing.T, runner *controllertest.GenericTestRunner[*mysqlv1alpha1.Database], target *mysqlv1alpha1.Database) mysqlv1alpha1.DatabaseStatus {
		updated, err := runner.Client.MysqlV1alpha1.GetDatabase(context.Background(), target.Namespace, target.Name, metav1.GetOptions{})
		assertion.MustNoError(t, err)
		return updated.Status
	}

	t.Run("CreateDatabase", func(t *testing.T) {
		db := &fakeSQLExecutor{}
		runner, controller := setup(t, db)
		target := newTarget()

		err := runner.Reconcile(controller.newReconciler(), target)
		assertion.MustNoError(t, err)

		assertion.Equal(t, db.queries, []fakeQuery{
			{Query: "CREATE DATABASE IF NOT EXISTS `git_data`"},
			{Query: "GRANT ALL PRIVILEGES ON `git\\_data`.* TO ?@'%'", Args: []any{"build"}},
		})
		assertion.True(t, db.closed)
		assertion.Equal(t, getStatus(t, runner, target), mysqlv1alpha1.DatabaseStatus{
			Phase:              mysqlv1alpha1.DatabasePhaseReady,
			ObservedGeneration: 1,
			Grants:             []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"ALL PRIVILEGES"}}},
		})
		assertion.Equal(t, target.Status, getStatus(t, runner, target))
	})

	t.Run("NotConnectWhenGenerationIsSame", func(t *testing.T) {
		db := &fakeSQLExecutor{}
		runner, controller := setup(t, db)
		target := newTarget(status(mysqlv1alpha1.DatabaseStatus{
			Phase:              mysqlv1alpha1.DatabasePhaseReady,
			ObservedGeneration: 1,
			Grants:             []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"ALL PRIVILEGES"}}},
		}))

		err := runner.Reconcile(controller.newReconciler(), target)
		assertion.MustNoError(t, err)

		assertion.Len(t, db.queries, 0)
		runner.AssertNoUnexpectedAction(t)
	})

	t.Run("RevokeRemovedGrants", func(t *testing.T) {
		db := &fakeSQLExecutor{}
		runner, controller := setup(t, db)
		target := newTarget(
			k8sfactory.Generation(2),
			grants(mysqlv1alpha1.Grant{User: "build", Privileges: []string{"SELECT"}}),
			status(mysqlv1alpha1.DatabaseStatus{
				Phase:              mysqlv1alpha1.DatabasePhaseReady,
				ObservedGeneration: 1,
				Grants: []mysqlv1alpha1.Grant{
					{User: "build", Privileges: []string{"SELECT", "INSERT"}},
					{User: "old", Privileges: []string{"SELECT"}},
				},
			}),
		)

		err := runner.Reconcile(controller.newReconciler(), target)
		assertion.MustNoError(t, err)

		assertion.Equal(t, db.queries, []fakeQuery{
			{Query: "CREATE DATABASE IF NOT EXISTS `git_data`"},
			{Query: "REVOKE INSERT ON `git\\_data`.* FROM ?@'%'", Args: []any{"build"}},
			{Query: "REVOKE SELECT ON `git\\_data`.* FROM ?@'%'", Args: []any{"old"}},
			{Query: "GRANT SELECT ON `git\\_data`.* TO ?@'%'", Args: []any{"build"}},
		})
		assertion.Equal(t, getStatus(t, runner, target), mysqlv1alpha1.DatabaseStatus{
			Phase:              mysqlv1alpha1.DatabasePhaseReady,
			ObservedGeneration: 2,
			Grants:             []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"SELECT"}}},
		})
	})

	t.Run("IgnoreNonexistingGrantOnRevoke", func(t *testing.T) {
		db := &fakeSQLExecutor{errors: map[string]error{"REVOKE": &mysql.MySQLError{Number: mysqlErrorNonexistingGrant}}}
		runner, controller := setup(t, db)
		target := newTarget(
			k8sfactory.Generation(2),
			grants(),
			status(mysqlv1alpha1.DatabaseStatus{
				Phase:              mysqlv1alpha1.DatabasePhaseReady,
				ObservedGeneration: 1,
				Grants:             []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"SELECT"}}},
			}),
		)

		err := runner.Reconcile(controller.newReconciler(), target)
		assertion.MustNoError(t, err)

		assertion.Equal(t, getStatus(t, runner, target), mysqlv1alpha1.DatabaseStatus{Phase: mysqlv1alpha1.DatabasePhaseReady, ObservedGeneration: 2})
	})

	t.Run("Failed", func(t *testing.T) {
		db := &fakeSQLExecutor{errors: map[string]error{"GRANT": errors.New("Can't find any matching row in the user table")}}
		runner, controller := setup(t, db)
		target := newTarget()

		err := runner.Reconcile(controller.newReconciler(), target)
		assertion.MustError(t, err)

		assertion.Equal(t, getStatus(t, runner, target), mysqlv1alpha1.DatabaseStatus{
			Phase:              mysqlv1alpha1.DatabasePhaseFailed,
			ObservedGeneration: 1,
			Message:            "Can't find any matching row in the user table",
		})
	})

	t.Run("RecoverFromFailed", func(t *testing.T) {
		db := &fakeSQLExecutor{}
		runner, controller := setup(t, db)
		target := newTarget(status(mysqlv1alpha1.DatabaseStatus{Phase: mysqlv1alpha1.DatabasePhaseFailed, ObservedGeneration: 1, Message: "error"}))

		err := runner.Reconcile(controller.newReconciler(), target)
		assertion.MustNoError(t, err)

		assertion.Equal(t, getStatus(t, runner, target), mysqlv1alpha1.DatabaseStatus{
			Phase:              mysqlv1alpha1.DatabasePhaseReady,
			ObservedGeneration: 1,
			Grants:             []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"ALL PRIVILEGES"}}},
		})
	})

	t.Run("InvalidPrivilege", func(t *testing.T) {
		db := &fakeSQLExecutor{}
		runner, controller := setup(t, db)
		target := newTarget(grants(mysqlv1alpha1.Grant{User: "build", Privileges: []string{"SELECT; DROP DATABASE build"}}))

		err := runner.Reconcile(controller.newReconciler(), target)
		assertion.MustError(t, err)

		assertion.Len(t, db.queries, 0)
		assertion.Equal(t, getStatus(t, runner, target).Phase, mysqlv1alpha1.DatabasePhaseFailed)
	})

	t.Run("FinalizeKeep", func(t *testing.T) {
		db := &fakeSQLExecutor{}
		runner, controller := setup(t, db)
		target := newTarget(
			k8sfactory.Delete,
			k8sfactory.Finalizer(mysqlDatabaseControllerFinalizerName),
			status(mysqlv1alpha1.DatabaseStatus{Grants: []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"ALL PRIVILEGES"}}}}),
		)

		err := runner.Finalize(controller.newReconciler(), target)
		assertion.MustNoError(t, err)

		assertion.Len(t, db.queries, 0)
		updated, err := runner.Client.MysqlV1alpha1.GetDatabase(context.Background(), target.Namespace, target.Name, metav1.GetOptions{})
		assertion.MustNoError(t, err)
		assertion.Len(t, updated.Finalizers, 0)
	})

	t.Run("FinalizeDelete", func(t *testing.T) {
		db := &fakeSQLExecutor{}
		runner, controller := setup(t, db)
		target := newTarget(
			k8sfactory.Delete,
			k8sfactory.Finalizer(mysqlDatabaseControllerFinalizerName),
			func(object any) {
				object.(*mysqlv1alpha1.Database).Spec.FinalizePolicy = mysqlv1alpha1.FinalizePolicyDelete
			},
			status(mysqlv1alpha1.DatabaseStatus{Grants: []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"ALL PRIVILEGES"}}}}),
		)

		err := runner.Finalize(controller.newReconciler(), target)
		assertion.MustNoError(t, err)

		assertion.Equal(t, db.queries, []fakeQuery{
			{Query: "REVOKE ALL PRIVILEGES ON `git\\_data`.* FROM ?@'%'", Args: []any{"build"}},
			{Query: "DROP DATABASE IF EXISTS `git_data`"},
		})
		updated, err := runner.Client.MysqlV1alpha1.GetDatabase(context.Background(), target.Namespace, target.Name, metav1.GetOptions{})
		assertion.MustNoError(t, err)
		assertion.Len(t, updated.Finalizers, 0)
	})
}

func TestValidateDatabase(t *testing.T) {
	old := mysqlv1alpha1.DatabaseSpec{
		Database: mysqlv1alpha1.DatabaseConfig{
			Name:   "git_data",
			Grants: []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"SELECT"}}},
		},
	}

	cases := []struct {
		Name      string
		Operation admissionv1.Operation
		Spec      func(*mysqlv1alpha1.DatabaseSpec)
		Denied    bool
	}{
		{Name: "NoChange", Operation: admissionv1.Update, Spec: func(*mysqlv1alpha1.DatabaseSpec) {}},
		{Name: "Grants", Operation: admissionv1.Update, Spec: func(s *mysqlv1alpha1.DatabaseSpec) {
			s.Database.Grants = []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"ALL PRIVILEGES"}}}
		}},
		{Name: "Name", Operation: admissionv1.Update, Spec: func(s *mysqlv1alpha1.DatabaseSpec) { s.Database.Name = "build" }, Denied: true},
		{Name: "InvalidPrivilege", Operation: admissionv1.Update, Spec: func(s *mysqlv1alpha1.DatabaseSpec) {
			s.Database.Grants = []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"SUPER"}}}
		}, Denied: true},
		{Name: "Create", Operation: admissionv1.Create, Spec: func(s *mysqlv1alpha1.DatabaseSpec) { s.Database.Name = "build" }},
		{Name: "CreateWithInvalidPrivilege", Operation: admissionv1.Create, Spec: func(s *mysqlv1alpha1.DatabaseSpec) {
			s.Database.Grants = []mysqlv1alpha1.Grant{{User: "build", Privileges: []string{"select"}}}
		}, Denied: true},
	}
	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			oldObj := k8sfactory.DatabaseFactory(nil, k8sfactory.Name("test"))
			oldObj.Spec = old
			newObj := oldObj.DeepCopy()
			tc.Spec(&newObj.Spec)
			oldRaw, err := json.Marshal(oldObj)
			assertion.MustNoError(t, err)
			newRaw, err := json.Marshal(newObj)
			assertion.MustNoError(t, err)

			err = ValidateDatabase(&admissionv1.AdmissionRequest{
				Operation: tc.Operation,
				Object:    runtime.RawExtension{Raw: newRaw},
				OldObject: runtime.RawExtension{Raw: oldRaw},
			})
			if tc.Denied {
				assertion.Error(t, err)
			} else {
				assertion.NoError(t, err)
			}
		})
	}
}

type fakeQuery struct {
	Query string
	Args  []any
}

type fakeSQLExecutor struct {
	// errors is the errors returned by the query which has the key as the prefix.
	errors  map[string]error
	queries []fakeQuery
	closed  bool
}

func (f *fakeSQLExecutor) ExecContext(_ context.Context, query string, args ...any) (sql.Result, error) {
	for k, v := range f.errors {
		if strings.HasPrefix(query, k) {
			return nil, v
		}
	}
	f.queries = append(f.queries, fakeQuery{Query: query, Args: args})
	return nil, nil
}

func (f *fakeSQLExecutor) Close() error {
	f.closed = true
	return nil
}
