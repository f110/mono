// Package acmedns provides the manager of the certificate which is issued by ACME with the DNS-01 challenge.
package acmedns

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"io/fs"
	"log/slog"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"go.f110.dev/xerrors"
	"golang.org/x/crypto/acme"

	"go.f110.dev/mono/go/logger"
)

const (
	LetsEncryptURL        = acme.LetsEncryptURL
	LetsEncryptStagingURL = "https://acme-staging-v02.api.letsencrypt.org/directory"

	checkInterval    = time.Hour
	maxRetryInterval = time.Hour
	issueTimeout     = 10 * time.Minute
	cleanUpTimeout   = time.Minute
)

// DNS01Solver provisions the TXT record for the DNS-01 challenge.
type DNS01Solver interface {
	// Present creates the TXT record and returns after the record becomes visible from the authoritative name servers.
	Present(ctx context.Context, name, value string) error
	// CleanUp deletes the TXT record which is created by Present.
	CleanUp(ctx context.Context, name, value string) error
}

// Manager issues the certificate and renews it before it expires.
// The account key and the certificate are stored in the directory per the ACME directory URL.
type Manager struct {
	client        *acme.Client
	solver        DNS01Solver
	email         string
	domains       []string
	certFile      string
	cert          atomic.Pointer[tls.Certificate]
	ready         chan struct{}
	readyOnce     sync.Once
	notAfterDesc  *prometheus.Desc
	retryInterval time.Duration
}

func NewManager(directoryURL, cacheDir, email string, domains []string, solver DNS01Solver) (*Manager, error) {
	if len(domains) == 0 {
		return nil, xerrors.NewWithStack("acmedns: domains are required")
	}
	u, err := url.Parse(directoryURL)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	dir := filepath.Join(cacheDir, u.Host)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, xerrors.WithStack(err)
	}

	var key crypto.Signer
	accountKeyFile := filepath.Join(dir, "account.key")
	if b, err := os.ReadFile(accountKeyFile); err == nil {
		block, _ := pem.Decode(b)
		if block == nil {
			return nil, xerrors.NewfWithStack("acmedns: %s is not PEM", accountKeyFile)
		}
		k, err := x509.ParseECPrivateKey(block.Bytes)
		if err != nil {
			return nil, xerrors.WithStack(err)
		}
		key = k
	} else if errors.Is(err, fs.ErrNotExist) {
		k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return nil, xerrors.WithStack(err)
		}
		der, err := x509.MarshalECPrivateKey(k)
		if err != nil {
			return nil, xerrors.WithStack(err)
		}
		if err := writeFileAtomic(accountKeyFile, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der})); err != nil {
			return nil, err
		}
		key = k
	} else {
		return nil, xerrors.WithStack(err)
	}

	m := &Manager{
		client:        &acme.Client{Key: key, DirectoryURL: directoryURL},
		solver:        solver,
		email:         email,
		domains:       domains,
		certFile:      filepath.Join(dir, domains[0]+".pem"),
		notAfterDesc:  prometheus.NewDesc("acme_certificate_not_after_timestamp_seconds", "The expiry of the certificate", nil, prometheus.Labels{"domain": domains[0]}),
		retryInterval: time.Minute,
		ready:         make(chan struct{}),
	}
	if b, err := os.ReadFile(m.certFile); err == nil {
		cert, err := tls.X509KeyPair(b, b)
		if err != nil {
			logger.Log.Warn("Ignore the broken certificate", slog.String("path", m.certFile), logger.E(err))
		} else {
			m.storeCertificate(&cert)
		}
	} else if !errors.Is(err, fs.ErrNotExist) {
		return nil, xerrors.WithStack(err)
	}
	return m, nil
}

// GetCertificate returns the current certificate. This is intended to be used as tls.Config.GetCertificate.
func (m *Manager) GetCertificate(_ *tls.ClientHelloInfo) (*tls.Certificate, error) {
	cert := m.cert.Load()
	if cert == nil {
		return nil, xerrors.NewWithStack("acmedns: the certificate is not issued yet")
	}
	return cert, nil
}

// Ready returns the channel which is closed when the certificate becomes available.
func (m *Manager) Ready() <-chan struct{} {
	return m.ready
}

// Run issues the certificate if it doesn't exist, doesn't cover the domains or the remaining validity is less than 1/3.
// Run checks the certificate periodically and retries with the backoff when the issuance fails. Run blocks until ctx is done.
func (m *Manager) Run(ctx context.Context) {
	retry := m.retryInterval
	for {
		wait := checkInterval
		cert := m.cert.Load()
		if cert == nil ||
			time.Now().After(cert.Leaf.NotAfter.Add(-cert.Leaf.NotAfter.Sub(cert.Leaf.NotBefore)/3)) ||
			slices.ContainsFunc(m.domains, func(d string) bool { return !slices.Contains(cert.Leaf.DNSNames, d) }) {
			if err := m.issue(ctx); err != nil {
				if ctx.Err() != nil {
					return
				}
				wait = retry
				if d, ok := acme.RateLimit(err); ok {
					wait = max(wait, d)
				}
				retry = min(retry*2, maxRetryInterval)
				logger.Log.Error("Failed to issue the certificate", slog.Any("domains", m.domains), slog.Duration("retry_after", wait), logger.E(err))
			} else {
				retry = m.retryInterval
				logger.Log.Info("Issued the certificate", slog.Any("domains", m.domains), slog.Time("not_after", m.cert.Load().Leaf.NotAfter))
			}
		}

		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
}

func (m *Manager) Describe(ch chan<- *prometheus.Desc) {
	ch <- m.notAfterDesc
}

func (m *Manager) Collect(ch chan<- prometheus.Metric) {
	cert := m.cert.Load()
	if cert == nil {
		return
	}
	ch <- prometheus.MustNewConstMetric(m.notAfterDesc, prometheus.GaugeValue, float64(cert.Leaf.NotAfter.Unix()))
}

func (m *Manager) issue(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, issueTimeout)
	defer cancel()

	var contact []string
	if m.email != "" {
		contact = append(contact, "mailto:"+m.email)
	}
	if _, err := m.client.Register(ctx, &acme.Account{Contact: contact}, acme.AcceptTOS); err != nil && !errors.Is(err, acme.ErrAccountAlreadyExists) {
		return xerrors.WithStack(err)
	}

	order, err := m.client.AuthorizeOrder(ctx, acme.DomainIDs(m.domains...))
	if err != nil {
		return xerrors.WithStack(err)
	}
	for _, u := range order.AuthzURLs {
		z, err := m.client.GetAuthorization(ctx, u)
		if err != nil {
			return xerrors.WithStack(err)
		}
		if z.Status == acme.StatusValid {
			continue
		}
		i := slices.IndexFunc(z.Challenges, func(c *acme.Challenge) bool { return c.Type == "dns-01" })
		if i < 0 {
			return xerrors.NewfWithStack("acmedns: dns-01 challenge is not offered for %s", z.Identifier.Value)
		}
		chal := z.Challenges[i]
		value, err := m.client.DNS01ChallengeRecord(chal.Token)
		if err != nil {
			return xerrors.WithStack(err)
		}
		name := "_acme-challenge." + z.Identifier.Value
		defer func() {
			ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), cleanUpTimeout)
			defer cancel()
			if err := m.solver.CleanUp(ctx, name, value); err != nil {
				logger.Log.Warn("Failed to clean up the TXT record", slog.String("name", name), logger.E(err))
			}
		}()
		if err := m.solver.Present(ctx, name, value); err != nil {
			return err
		}
		if _, err := m.client.Accept(ctx, chal); err != nil {
			return xerrors.WithStack(err)
		}
		if _, err := m.client.WaitAuthorization(ctx, z.URI); err != nil {
			return xerrors.WithStack(err)
		}
	}
	order, err = m.client.WaitOrder(ctx, order.URI)
	if err != nil {
		return xerrors.WithStack(err)
	}

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return xerrors.WithStack(err)
	}
	csr, err := x509.CreateCertificateRequest(rand.Reader, &x509.CertificateRequest{Subject: pkix.Name{CommonName: m.domains[0]}, DNSNames: m.domains}, key)
	if err != nil {
		return xerrors.WithStack(err)
	}
	chain, _, err := m.client.CreateCertFromOrder(ctx, order, csr, true)
	if err != nil {
		return xerrors.WithStack(err)
	}
	var buf bytes.Buffer
	for _, v := range chain {
		if err := pem.Encode(&buf, &pem.Block{Type: "CERTIFICATE", Bytes: v}); err != nil {
			return xerrors.WithStack(err)
		}
	}
	der, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return xerrors.WithStack(err)
	}
	if err := pem.Encode(&buf, &pem.Block{Type: "EC PRIVATE KEY", Bytes: der}); err != nil {
		return xerrors.WithStack(err)
	}
	cert, err := tls.X509KeyPair(buf.Bytes(), buf.Bytes())
	if err != nil {
		return xerrors.WithStack(err)
	}
	if err := writeFileAtomic(m.certFile, buf.Bytes()); err != nil {
		return err
	}
	m.storeCertificate(&cert)
	return nil
}

func (m *Manager) storeCertificate(cert *tls.Certificate) {
	m.cert.Store(cert)
	m.readyOnce.Do(func() { close(m.ready) })
}

func writeFileAtomic(name string, data []byte) error {
	f, err := os.CreateTemp(filepath.Dir(name), ".tmp-")
	if err != nil {
		return xerrors.WithStack(err)
	}
	defer os.Remove(f.Name())
	if _, err := f.Write(data); err != nil {
		f.Close()
		return xerrors.WithStack(err)
	}
	if err := f.Close(); err != nil {
		return xerrors.WithStack(err)
	}
	if err := os.Rename(f.Name(), name); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}
