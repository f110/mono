package certutil

import (
	"crypto/x509"
	"crypto/x509/pkix"
	"os"
	"path/filepath"
	"testing"
	"time"

	"go.f110.dev/mono/go/testing/assertion"
)

func TestCA(t *testing.T) {
	dir := t.TempDir()
	certPath, keyPath := filepath.Join(dir, "ca.pem"), filepath.Join(dir, "ca-key.pem")

	_, err := LoadCA(certPath, keyPath)
	assertion.MustError(t, err)

	created, err := NewCA(pkix.Name{CommonName: "test CA"}, time.Hour)
	assertion.MustNoError(t, err)
	assertion.True(t, created.Certificate().IsCA)
	assertion.Equal(t, created.key.Curve.Params().Name, "P-384")
	assertion.MustNoError(t, created.Save(certPath, keyPath))
	info, err := os.Stat(keyPath)
	assertion.MustNoError(t, err)
	assertion.Equal(t, info.Mode().Perm(), os.FileMode(0600))

	loaded, err := LoadCA(certPath, keyPath)
	assertion.MustNoError(t, err)
	assertion.True(t, loaded.Certificate().Equal(created.Certificate()))
}

func TestIssueServerCertificate(t *testing.T) {
	ca, err := NewCA(pkix.Name{CommonName: "test CA"}, time.Hour)
	assertion.MustNoError(t, err)

	c, err := ca.IssueServerCertificate([]string{"localhost", "127.0.0.1", "::1"}, time.Hour)
	assertion.MustNoError(t, err)
	leaf, err := x509.ParseCertificate(c.Certificate[0])
	assertion.MustNoError(t, err)

	roots := x509.NewCertPool()
	roots.AddCert(ca.Certificate())
	for _, v := range []string{"localhost", "127.0.0.1", "::1"} {
		_, err := leaf.Verify(x509.VerifyOptions{DNSName: v, Roots: roots})
		assertion.MustNoError(t, err)
	}
	_, err = leaf.Verify(x509.VerifyOptions{DNSName: "example.com", Roots: roots})
	assertion.MustError(t, err)
}
