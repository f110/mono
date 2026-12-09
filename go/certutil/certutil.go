// Package certutil provides the certificate authority which issues the certificates.
package certutil

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"os"
	"os/exec"
	"time"

	"go.f110.dev/xerrors"
)

const (
	systemKeychain   = "/Library/Keychains/System.keychain"
	serialNumberBits = 128
)

// CA is the certificate authority. The key of the CA is ECDSA P-384.
type CA struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
}

// NewCA creates the CA of subject which is valid for validity.
func NewCA(subject pkix.Name, validity time.Duration) (*CA, error) {
	key, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	serial, err := serialNumber()
	if err != nil {
		return nil, err
	}
	tmpl := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               subject,
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(validity),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
		MaxPathLenZero:        true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	return &CA{cert: cert, key: key}, nil
}

// LoadCA reads the certificate and the private key of the CA written by Save.
func LoadCA(certPath, keyPath string) (*CA, error) {
	certDER, err := readPEM(certPath)
	if err != nil {
		return nil, err
	}
	cert, err := x509.ParseCertificate(certDER)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	keyDER, err := readPEM(keyPath)
	if err != nil {
		return nil, err
	}
	key, err := x509.ParseECPrivateKey(keyDER)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	return &CA{cert: cert, key: key}, nil
}

// Save writes the certificate and the private key of the CA in PEM. Only the owner can read the private key.
func (c *CA) Save(certPath, keyPath string) error {
	keyDER, err := x509.MarshalECPrivateKey(c.key)
	if err != nil {
		return xerrors.WithStack(err)
	}
	if err := os.WriteFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}), 0600); err != nil {
		return xerrors.WithStack(err)
	}
	if err := os.WriteFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.cert.Raw}), 0644); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

// Certificate returns the certificate of the CA.
func (c *CA) Certificate() *x509.Certificate {
	return c.cert
}

// Trusted returns true if the system trusts the CA.
func (c *CA) Trusted() bool {
	_, err := c.cert.Verify(x509.VerifyOptions{})
	return err == nil
}

// IssueServerCertificate issues the certificate of the server for hosts which is valid for validity. The host is the
// DNS name or the IP address.
func (c *CA) IssueServerCertificate(hosts []string, validity time.Duration) (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, xerrors.WithStack(err)
	}
	serial, err := serialNumber()
	if err != nil {
		return tls.Certificate{}, err
	}
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: hosts[0], Organization: c.cert.Subject.Organization},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(validity),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	for _, v := range hosts {
		if ip := net.ParseIP(v); ip != nil {
			tmpl.IPAddresses = append(tmpl.IPAddresses, ip)
		} else {
			tmpl.DNSNames = append(tmpl.DNSNames, v)
		}
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, c.cert, &key.PublicKey, c.key)
	if err != nil {
		return tls.Certificate{}, xerrors.WithStack(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, nil
}

// TrustInSystemKeychain adds the certificate of certPath to the system keychain of macOS as the trusted root. sudo asks
// the password of the user.
func TrustInSystemKeychain(ctx context.Context, certPath string) error {
	cmd := exec.CommandContext(ctx, "sudo", "security", "add-trusted-cert", "-d", "-r", "trustRoot", "-k", systemKeychain, certPath)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return xerrors.WithStack(err)
	}
	return nil
}

func readPEM(path string) ([]byte, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	block, _ := pem.Decode(b)
	if block == nil {
		return nil, xerrors.Newf("%s is not PEM", path)
	}
	return block.Bytes, nil
}

func serialNumber() (*big.Int, error) {
	n, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), serialNumberBits))
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	return n, nil
}
