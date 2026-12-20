package acmedns

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	dto "github.com/prometheus/client_model/go"

	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/testing/assertion"
)

func TestManager(t *testing.T) {
	logger.Init()
	ca := newFakeACMEServer(t)
	solver := &fakeSolver{records: make(map[string]string)}
	cacheDir := t.TempDir()

	m, err := NewManager(ca.URL+"/directory", cacheDir, "admin@f110.dev", []string{"login.f110.dev"}, solver)
	assertion.MustNoError(t, err)
	_, err = m.GetCertificate(nil)
	assertion.MustError(t, err)
	assertion.False(t, isClosed(m.Ready()))

	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		m.Run(ctx)
		close(done)
	}()
	cert := waitCertificate(t, m, nil)
	assertion.True(t, isClosed(m.Ready()))
	cancel()
	<-done
	assertion.Equal(t, cert.Leaf.DNSNames, []string{"login.f110.dev"})
	assertion.Equal(t, ca.issued, 1)
	assertion.Equal(t, solver.presented, []string{"_acme-challenge.login.f110.dev"})
	assertion.Equal(t, len(solver.records), 0)
	assertion.Equal(t, ca.accounts, []string{"mailto:admin@f110.dev"})

	u, err := url.Parse(ca.URL)
	assertion.MustNoError(t, err)
	assertion.True(t, fileExists(filepath.Join(cacheDir, u.Host, "account.key")))
	assertion.True(t, fileExists(filepath.Join(cacheDir, u.Host, "login.f110.dev.pem")))
	metrics := make(chan prometheus.Metric, 1)
	m.Collect(metrics)
	var metric dto.Metric
	assertion.MustNoError(t, (<-metrics).Write(&metric))
	assertion.Equal(t, metric.GetGauge().GetValue(), float64(cert.Leaf.NotAfter.Unix()))
	assertion.Equal(t, metric.GetLabel()[0].GetValue(), "login.f110.dev")

	t.Run("NotRenewValidCertificate", func(t *testing.T) {
		m, err := NewManager(ca.URL+"/directory", cacheDir, "admin@f110.dev", []string{"login.f110.dev"}, solver)
		assertion.MustNoError(t, err)
		loaded, err := m.GetCertificate(nil)
		assertion.MustNoError(t, err)
		assertion.True(t, isClosed(m.Ready()))
		assertion.Equal(t, loaded.Leaf.SerialNumber.String(), cert.Leaf.SerialNumber.String())

		ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
		defer cancel()
		m.Run(ctx)
		assertion.Equal(t, ca.issued, 1)
	})

	t.Run("RenewCertificateCloseToExpire", func(t *testing.T) {
		ca.validity = 3 * time.Hour
		ca.notBefore = time.Now().Add(-2 * time.Hour)
		m, err := NewManager(ca.URL+"/directory", cacheDir, "admin@f110.dev", []string{"login.f110.dev"}, solver)
		assertion.MustNoError(t, err)
		assertion.MustNoError(t, m.issue(t.Context()))
		old, err := m.GetCertificate(nil)
		assertion.MustNoError(t, err)

		ca.validity = 90 * 24 * time.Hour
		ca.notBefore = time.Now()
		m, err = NewManager(ca.URL+"/directory", cacheDir, "admin@f110.dev", []string{"login.f110.dev"}, solver)
		assertion.MustNoError(t, err)
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		go m.Run(ctx)
		renewed := waitCertificate(t, m, old.Leaf.SerialNumber)
		assertion.True(t, renewed.Leaf.NotAfter.After(old.Leaf.NotAfter))
		assertion.Equal(t, len(ca.accounts), 1)
	})

	t.Run("RetryAfterFailure", func(t *testing.T) {
		m, err := NewManager(ca.URL+"/directory", t.TempDir(), "", []string{"login.f110.dev"}, solver)
		assertion.MustNoError(t, err)
		m.retryInterval = 10 * time.Millisecond
		ca.failFinalize = 2
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		go m.Run(ctx)
		waitCertificate(t, m, nil)
		assertion.Equal(t, ca.failFinalize, 0)
	})
}

func waitCertificate(t *testing.T, m *Manager, oldSerial *big.Int) *tls.Certificate {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if cert, err := m.GetCertificate(nil); err == nil && (oldSerial == nil || cert.Leaf.SerialNumber.Cmp(oldSerial) != 0) {
			return cert
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("the certificate is not issued")
	return nil
}

func isClosed(ch <-chan struct{}) bool {
	select {
	case <-ch:
		return true
	default:
		return false
	}
}

func fileExists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}

type fakeSolver struct {
	mu        sync.Mutex
	records   map[string]string
	presented []string
}

func (s *fakeSolver) Present(_ context.Context, name, value string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.records[name] = value
	s.presented = append(s.presented, name)
	return nil
}

func (s *fakeSolver) CleanUp(_ context.Context, name, _ string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.records, name)
	return nil
}

// fakeACMEServer is the minimum ACME server which issues the certificate without verifying the signature of the requests.
type fakeACMEServer struct {
	*httptest.Server

	caCert *x509.Certificate
	caKey  *ecdsa.PrivateKey

	mu           sync.Mutex
	validity     time.Duration
	notBefore    time.Time
	accounts     []string
	issued       int
	failFinalize int
	authzValid   bool
	orderStatus  string
	certPEM      []byte
}

func newFakeACMEServer(t *testing.T) *fakeACMEServer {
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	assertion.MustNoError(t, err)
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "fake ca"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(365 * 24 * time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, caKey.Public(), caKey)
	assertion.MustNoError(t, err)
	caCert, err := x509.ParseCertificate(der)
	assertion.MustNoError(t, err)

	s := &fakeACMEServer{caCert: caCert, caKey: caKey, validity: 90 * 24 * time.Hour, notBefore: time.Now()}
	s.Server = httptest.NewServer(http.HandlerFunc(s.serveHTTP))
	t.Cleanup(s.Close)
	return s
}

func (s *fakeACMEServer) serveHTTP(w http.ResponseWriter, req *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()

	w.Header().Set("Replay-Nonce", fmt.Sprintf("nonce-%d", time.Now().UnixNano()))
	var payload []byte
	if req.Method == http.MethodPost {
		var jws struct {
			Payload string `json:"payload"`
		}
		if err := json.NewDecoder(req.Body).Decode(&jws); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		b, err := base64.RawURLEncoding.DecodeString(jws.Payload)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		payload = b
	}

	authz := func() map[string]any {
		status := "pending"
		if s.authzValid {
			status = "valid"
		}
		return map[string]any{
			"status":     status,
			"identifier": map[string]string{"type": "dns", "value": "login.f110.dev"},
			"challenges": []map[string]string{
				{"type": "http-01", "url": s.URL + "/challenge/http", "token": "http-token", "status": "pending"},
				{"type": "dns-01", "url": s.URL + "/challenge/dns", "token": "dns-token", "status": status},
			},
		}
	}
	order := func() map[string]any {
		return map[string]any{
			"status":         s.orderStatus,
			"identifiers":    []map[string]string{{"type": "dns", "value": "login.f110.dev"}},
			"authorizations": []string{s.URL + "/authz"},
			"finalize":       s.URL + "/finalize",
			"certificate":    s.URL + "/certificate",
		}
	}

	switch req.URL.Path {
	case "/directory":
		writeJSON(w, http.StatusOK, map[string]string{
			"newNonce":   s.URL + "/nonce",
			"newAccount": s.URL + "/account",
			"newOrder":   s.URL + "/order",
		})
	case "/nonce":
		w.WriteHeader(http.StatusOK)
	case "/account":
		w.Header().Set("Location", s.URL+"/account/1")
		if len(s.accounts) > 0 {
			writeJSON(w, http.StatusOK, map[string]string{"status": "valid"})
			return
		}
		var acct struct {
			Contact []string `json:"contact"`
		}
		_ = json.Unmarshal(payload, &acct)
		s.accounts = append(s.accounts, acct.Contact...)
		if len(acct.Contact) == 0 {
			s.accounts = append(s.accounts, "")
		}
		writeJSON(w, http.StatusCreated, map[string]string{"status": "valid"})
	case "/order":
		s.authzValid = false
		s.orderStatus = "pending"
		w.Header().Set("Location", s.URL+"/order/1")
		writeJSON(w, http.StatusCreated, order())
	case "/order/1":
		w.Header().Set("Location", s.URL+"/order/1")
		writeJSON(w, http.StatusOK, order())
	case "/authz":
		writeJSON(w, http.StatusOK, authz())
	case "/challenge/dns":
		s.authzValid = true
		s.orderStatus = "ready"
		writeJSON(w, http.StatusOK, map[string]string{"type": "dns-01", "url": s.URL + "/challenge/dns", "token": "dns-token", "status": "valid"})
	case "/finalize":
		if s.failFinalize > 0 {
			s.failFinalize--
			writeJSON(w, http.StatusBadRequest, map[string]string{"type": "urn:ietf:params:acme:error:badCSR", "detail": "injected failure"})
			return
		}
		var in struct {
			CSR string `json:"csr"`
		}
		_ = json.Unmarshal(payload, &in)
		b, err := base64.RawURLEncoding.DecodeString(in.CSR)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		csr, err := x509.ParseCertificateRequest(b)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		s.issued++
		tmpl := &x509.Certificate{
			SerialNumber: big.NewInt(time.Now().UnixNano()),
			Subject:      csr.Subject,
			DNSNames:     csr.DNSNames,
			NotBefore:    s.notBefore,
			NotAfter:     s.notBefore.Add(s.validity),
			KeyUsage:     x509.KeyUsageDigitalSignature,
			ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		}
		der, err := x509.CreateCertificate(rand.Reader, tmpl, s.caCert, csr.PublicKey, s.caKey)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		s.certPEM = append(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: s.caCert.Raw})...)
		s.orderStatus = "valid"
		w.Header().Set("Location", s.URL+"/order/1")
		writeJSON(w, http.StatusOK, order())
	case "/certificate":
		w.Header().Set("Content-Type", "application/pem-certificate-chain")
		_, _ = w.Write(s.certPEM)
	default:
		http.NotFound(w, req)
	}
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
