package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/netutil"
)

func TestSimpleHTTPServer_init(t *testing.T) {
	conf := `
server {
	listen = ":8081";

	path "/" {
		proxy = "127.0.0.1:10000";
	}
}

server {
	listen = ":8082";

	path "/static" {
		root = "/static";
	}

	path "/api" {
		proxy = "127.0.0.1:10001";
	}
}`
	f, err := os.CreateTemp(t.TempDir(), "")
	require.NoError(t, err)
	f.WriteString(conf)

	s := NewSimpleHTTPServer()
	s.configFile = f.Name()
	_, err = s.init(context.Background())
	require.NoError(t, err)
}

func TestSimpleHTTPServer(t *testing.T) {
	logger.Init()
	s1 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		fmt.Fprint(w, "proxy ok")
	}))
	t.Cleanup(func() {
		s1.Close()
	})
	s1URL, err := url.Parse(s1.URL)
	require.NoError(t, err)
	documentRoot := t.TempDir()
	err = os.WriteFile(filepath.Join(documentRoot, "foo"), []byte("file ok"), 0644)
	require.NoError(t, err)

	port1, err := netutil.FindUnusedPort()
	require.NoError(t, err)
	port2, err := netutil.FindUnusedPort()
	require.NoError(t, err)

	conf := `
server {
	listen: "127.0.0.1:%d"

	path "/*" {
		proxy: "http://%s"
	}
}

server {
	listen = "127.0.0.1:%d"

	path "/*" {
		root = "%s";
	}
}`
	renderedConf := fmt.Sprintf(conf, port1, s1URL.Host, port2, documentRoot)
	f, err := os.CreateTemp(t.TempDir(), "")
	require.NoError(t, err)
	_, err = f.WriteString(renderedConf)
	require.NoError(t, err)

	s := NewSimpleHTTPServer()
	s.configFile = f.Name()
	closeCh := make(chan struct{})
	go func() {
		err := s.LoopContext(context.Background())
		require.NoError(t, err)
		close(closeCh)
	}()
	err = netutil.WaitListen(fmt.Sprintf("127.0.0.1:%d", port1), time.Second)
	require.NoError(t, err)
	err = netutil.WaitListen(fmt.Sprintf("127.0.0.1:%d", port2), time.Second)
	require.NoError(t, err)

	res, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/ok", port1))
	require.NoError(t, err)
	buf, err := io.ReadAll(res.Body)
	require.NoError(t, err)
	require.NoError(t, res.Body.Close())
	assert.Equal(t, []byte("proxy ok"), buf)

	res, err = http.Get(fmt.Sprintf("http://127.0.0.1:%d/foo", port2))
	require.NoError(t, err)
	buf, err = io.ReadAll(res.Body)
	require.NoError(t, err)
	require.NoError(t, res.Body.Close())
	assert.Equal(t, []byte("file ok"), buf)

	s.FSM.Shutdown()
	select {
	case <-time.After(time.Second):
		require.Fail(t, "timed out")
	case <-closeCh:
	}
}

func TestSimpleHTTPServer_HealthCheckPath(t *testing.T) {
	logger.Init()
	documentRoot := t.TempDir()
	require.NoError(t, os.WriteFile(filepath.Join(documentRoot, "foo"), []byte("file ok"), 0644))
	logFile := filepath.Join(t.TempDir(), "access.log")
	require.NoError(t, os.WriteFile(logFile, nil, 0644))

	port, err := netutil.FindUnusedPort()
	require.NoError(t, err)

	conf := `
server {
	listen = "127.0.0.1:%d"
	access_log = "%s"

	path "/healthz" {
		status = 200
		disable_access_log = true
	}

	path "/*" {
		root = "%s";
	}
}`
	renderedConf := fmt.Sprintf(conf, port, logFile, documentRoot)
	f, err := os.CreateTemp(t.TempDir(), "")
	require.NoError(t, err)
	_, err = f.WriteString(renderedConf)
	require.NoError(t, err)

	s := NewSimpleHTTPServer()
	s.configFile = f.Name()
	closeCh := make(chan struct{})
	go func() {
		require.NoError(t, s.LoopContext(context.Background()))
		close(closeCh)
	}()
	require.NoError(t, netutil.WaitListen(fmt.Sprintf("127.0.0.1:%d", port), time.Second))

	res, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/healthz", port))
	require.NoError(t, err)
	require.NoError(t, res.Body.Close())
	assert.Equal(t, http.StatusOK, res.StatusCode)

	res, err = http.Get(fmt.Sprintf("http://127.0.0.1:%d/foo", port))
	require.NoError(t, err)
	require.NoError(t, res.Body.Close())

	s.FSM.Shutdown()
	select {
	case <-time.After(time.Second):
		require.Fail(t, "timed out")
	case <-closeCh:
	}

	buf, err := os.ReadFile(logFile)
	require.NoError(t, err)
	assert.NotContains(t, string(buf), "/healthz", "health check path must not be logged")
	assert.Contains(t, string(buf), "/foo", "normal request must be logged")
}

func TestSimpleHTTPServer_Redirect(t *testing.T) {
	logger.Init()
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		fmt.Fprint(w, "proxy ok")
	}))
	t.Cleanup(backend.Close)
	backendURL, err := url.Parse(backend.URL)
	require.NoError(t, err)

	port, err := netutil.FindUnusedPort()
	require.NoError(t, err)

	conf := `
server {
	listen = "127.0.0.1:%d"

	path "/" {
		redirect = "/select/vmui/"
	}

	path "/moved" {
		redirect = "/new"
		status = 301
	}

	path "/*" {
		proxy = "http://%s"
	}
}`
	f, err := os.CreateTemp(t.TempDir(), "")
	require.NoError(t, err)
	_, err = f.WriteString(fmt.Sprintf(conf, port, backendURL.Host))
	require.NoError(t, err)

	s := NewSimpleHTTPServer()
	s.configFile = f.Name()
	closeCh := make(chan struct{})
	go func() {
		require.NoError(t, s.LoopContext(context.Background()))
		close(closeCh)
	}()
	require.NoError(t, netutil.WaitListen(fmt.Sprintf("127.0.0.1:%d", port), time.Second))

	client := &http.Client{
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	res, err := client.Get(fmt.Sprintf("http://127.0.0.1:%d/", port))
	require.NoError(t, err)
	require.NoError(t, res.Body.Close())
	assert.Equal(t, http.StatusFound, res.StatusCode)
	assert.Equal(t, "/select/vmui/", res.Header.Get("Location"))

	res, err = client.Get(fmt.Sprintf("http://127.0.0.1:%d/moved", port))
	require.NoError(t, err)
	require.NoError(t, res.Body.Close())
	assert.Equal(t, http.StatusMovedPermanently, res.StatusCode)
	assert.Equal(t, "/new", res.Header.Get("Location"))

	res, err = client.Get(fmt.Sprintf("http://127.0.0.1:%d/select/vmui/", port))
	require.NoError(t, err)
	buf, err := io.ReadAll(res.Body)
	require.NoError(t, err)
	require.NoError(t, res.Body.Close())
	assert.Equal(t, http.StatusOK, res.StatusCode)
	assert.Equal(t, []byte("proxy ok"), buf)

	client.CloseIdleConnections()
	s.FSM.Shutdown()
	select {
	case <-time.After(time.Second):
		require.Fail(t, "timed out")
	case <-closeCh:
	}
}

func TestSimpleHTTPServer_ACME(t *testing.T) {
	logger.Init()
	var gotHost string
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		gotHost = req.Host
		fmt.Fprint(w, "proxy ok")
	}))
	t.Cleanup(backend.Close)
	backendURL, err := url.Parse(backend.URL)
	require.NoError(t, err)

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "login.f110.dev"},
		DNSNames:     []string{"login.f110.dev"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(90 * 24 * time.Hour),
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, key.Public(), key)
	require.NoError(t, err)
	keyDER, err := x509.MarshalECPrivateKey(key)
	require.NoError(t, err)
	cacheDir := t.TempDir()
	require.NoError(t, os.MkdirAll(filepath.Join(cacheDir, "acme.example.com"), 0700))
	certPEM := append(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})...)
	require.NoError(t, os.WriteFile(filepath.Join(cacheDir, "acme.example.com", "login.f110.dev.pem"), certPEM, 0600))
	tokenFile := filepath.Join(t.TempDir(), "token")
	require.NoError(t, os.WriteFile(tokenFile, []byte("token\n"), 0600))

	port, err := netutil.FindUnusedPort()
	require.NoError(t, err)
	metricsPort, err := netutil.FindUnusedPort()
	require.NoError(t, err)

	conf := `
metrics = "127.0.0.1:%d"

server {
	listen = "127.0.0.1:%d"

	acme {
		directory = "https://acme.example.com/directory"
		email = "admin@f110.dev"
		domain = "login.f110.dev"
		cache_dir = "%s"
		cloudflare_api_token_file = "%s"
	}

	path "/*" {
		proxy = "http://%s"
	}
}`
	f, err := os.CreateTemp(t.TempDir(), "")
	require.NoError(t, err)
	_, err = f.WriteString(fmt.Sprintf(conf, metricsPort, port, cacheDir, tokenFile, backendURL.Host))
	require.NoError(t, err)

	s := NewSimpleHTTPServer()
	s.configFile = f.Name()
	closeCh := make(chan struct{})
	go func() {
		require.NoError(t, s.LoopContext(context.Background()))
		close(closeCh)
	}()
	require.NoError(t, netutil.WaitListen(fmt.Sprintf("127.0.0.1:%d", port), time.Second))
	require.NoError(t, netutil.WaitListen(fmt.Sprintf("127.0.0.1:%d", metricsPort), time.Second))

	leaf, err := x509.ParseCertificate(der)
	require.NoError(t, err)
	pool := x509.NewCertPool()
	pool.AddCert(leaf)
	client := &http.Client{
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{RootCAs: pool},
			DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(ctx, network, fmt.Sprintf("127.0.0.1:%d", port))
			},
		},
	}
	res, err := client.Get("https://login.f110.dev/.well-known/openid-configuration")
	require.NoError(t, err)
	buf, err := io.ReadAll(res.Body)
	require.NoError(t, err)
	require.NoError(t, res.Body.Close())
	assert.Equal(t, []byte("proxy ok"), buf)
	assert.Equal(t, "login.f110.dev", gotHost)

	res, err = http.Get(fmt.Sprintf("http://127.0.0.1:%d/metrics", metricsPort))
	require.NoError(t, err)
	buf, err = io.ReadAll(res.Body)
	require.NoError(t, err)
	require.NoError(t, res.Body.Close())
	assert.Contains(t, string(buf), fmt.Sprintf(`acme_certificate_not_after_timestamp_seconds{domain="login.f110.dev"} %g`, float64(leaf.NotAfter.Unix())))

	client.CloseIdleConnections()
	s.FSM.Shutdown()
	select {
	case <-time.After(time.Second):
		require.Fail(t, "timed out")
	case <-closeCh:
	}
}

func TestSimpleHTTPServer_ACMEWithoutCertificate(t *testing.T) {
	logger.Init()
	tokenFile := filepath.Join(t.TempDir(), "token")
	require.NoError(t, os.WriteFile(tokenFile, []byte("token"), 0600))
	port, err := netutil.FindUnusedPort()
	require.NoError(t, err)
	metricsPort, err := netutil.FindUnusedPort()
	require.NoError(t, err)

	conf := `
metrics = "127.0.0.1:%d"

server {
	listen = "127.0.0.1:%d"

	acme {
		directory = "http://127.0.0.1:1/directory"
		domain = "login.f110.dev"
		cache_dir = "%s"
		cloudflare_api_token_file = "%s"
	}

	path "/*" {
		status = 200
	}
}`
	f, err := os.CreateTemp(t.TempDir(), "")
	require.NoError(t, err)
	_, err = f.WriteString(fmt.Sprintf(conf, metricsPort, port, t.TempDir(), tokenFile))
	require.NoError(t, err)

	s := NewSimpleHTTPServer()
	s.configFile = f.Name()
	closeCh := make(chan struct{})
	go func() {
		require.NoError(t, s.LoopContext(context.Background()))
		close(closeCh)
	}()
	assert.Error(t, netutil.WaitListen(fmt.Sprintf("127.0.0.1:%d", port), 500*time.Millisecond), "must not listen before the certificate is issued")
	assert.Error(t, netutil.WaitListen(fmt.Sprintf("127.0.0.1:%d", metricsPort), 10*time.Millisecond), "must not listen before the certificate is issued")
	select {
	case <-closeCh:
		require.Fail(t, "the server must keep running while waiting for the certificate")
	default:
	}

	s.FSM.Shutdown()
	select {
	case <-time.After(time.Second):
		require.Fail(t, "timed out")
	case <-closeCh:
	}
}
