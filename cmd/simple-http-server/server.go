package main

import (
	"cmp"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"log/slog"
	"net/http"
	"net/http/httputil"
	"net/http/pprof"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/nissy/bon"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"go.f110.dev/xerrors"

	"go.f110.dev/mono/go/acmedns"
	"go.f110.dev/mono/go/cli/flag"
	"go.f110.dev/mono/go/cloudflare"
	"go.f110.dev/mono/go/ctxutil"
	"go.f110.dev/mono/go/fsm"
	"go.f110.dev/mono/go/http/httpserver"
	"go.f110.dev/mono/go/logger"
)

type SimpleHTTPServer struct {
	*fsm.FSM

	config   *Config
	servers  []*http.Server
	managers []*acmedns.Manager
	ctx      context.Context
	cancel   context.CancelFunc

	// flags
	configFile string
}

const (
	stateInit fsm.State = iota
	stateSetupServer
	stateWaitCertificate
	stateStartServer
	stateShutdown
)

func NewSimpleHTTPServer() *SimpleHTTPServer {
	s := &SimpleHTTPServer{}
	s.FSM = fsm.NewFSM(
		map[fsm.State]fsm.StateFunc{
			stateInit:            s.init,
			stateSetupServer:     s.setupServer,
			stateWaitCertificate: s.waitCertificate,
			stateStartServer:     s.startServer,
			stateShutdown:        s.shutdown,
		},
		stateInit,
		stateShutdown,
	)
	s.FSM.CloseContext = func() (context.Context, context.CancelFunc) {
		return ctxutil.WithTimeout(context.Background(), 30*time.Second)
	}
	s.FSM.DisableErrorOutput = true
	return s
}

func (s *SimpleHTTPServer) SetFlags(fs *flag.FlagSet) {
	fs.String("config", "Config file path").Shorthand("c").Var(&s.configFile).Required()
}

func (s *SimpleHTTPServer) init(_ context.Context) (fsm.State, error) {
	if err := s.readConfig(); err != nil {
		return fsm.Error(err)
	}

	return fsm.Next(stateSetupServer)
}

func (s *SimpleHTTPServer) readConfig() error {
	conf, err := readConfigFile(s.configFile)
	if err != nil {
		return err
	}
	for _, v := range conf.Servers() {
		switch c := v.Path.(type) {
		case map[string]any:
			for p, e := range c {
				val, ok := e.(map[string]any)
				if !ok {
					continue
				}
				pc, err := parsePathConfig(p, val)
				if err != nil {
					return err
				}
				v.path = append(v.path, pc)
			}
		case []any:
			for _, e := range c {
				entry, ok := e.(map[string]any)
				if !ok {
					continue
				}
				for p, va := range entry {
					val := va.(map[string]any)
					pc, err := parsePathConfig(p, val)
					if err != nil {
						return err
					}
					v.path = append(v.path, pc)
				}
			}
		default:
			log.Printf("%T", c)
		}
	}
	s.config = conf

	return nil
}

func parsePathConfig(path string, val map[string]any) (*PathConfig, error) {
	pc := &PathConfig{Path: path}
	if v, ok := val["proxy"]; ok {
		pc.Proxy = v.(string)
	}
	if v, ok := val["root"]; ok {
		pc.Root = v.(string)
	}
	if v, ok := val["redirect"]; ok {
		pc.Redirect = v.(string)
	}
	if v, ok := val["access_log"]; ok {
		pc.AccessLog = v.(string)
	}
	if v, ok := val["disable_access_log"]; ok {
		pc.DisableAccessLog = v.(bool)
	}
	if v, ok := val["status"]; ok {
		pc.Status = int(v.(float64))
	}
	if v, ok := val["git"]; ok {
		buf, err := json.Marshal(v)
		if err != nil {
			return nil, xerrors.WithStack(err)
		}
		var backend GitBackend
		if err := json.Unmarshal(buf, &backend); err != nil {
			return nil, xerrors.WithStack(err)
		}
		pc.GitBackend = &backend
	}
	return pc, nil
}

var allMethods = []string{
	http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut, http.MethodPatch,
	http.MethodDelete, http.MethodConnect, http.MethodOptions, http.MethodTrace,
}

func (s *SimpleHTTPServer) setupServer(ctx context.Context) (fsm.State, error) {
	if len(s.config.Servers()) == 0 {
		return fsm.Error(errors.New("there is no server"))
	}

	s.ctx, s.cancel = context.WithCancel(ctx)
	registry := prometheus.NewRegistry()
	accessLogger := make(map[string]bon.Middleware)
	for _, v := range s.config.Servers() {
		router := bon.NewRouter()
		server := &http.Server{
			Addr:    v.Listen,
			Handler: router,
		}
		if v.ACME != nil {
			if v.ACME.Domain == "" || v.ACME.CacheDir == "" {
				return fsm.Error(xerrors.NewfWithStack("domain and cache_dir of acme are required: %s", v.Listen))
			}
			token, err := os.ReadFile(v.ACME.CloudflareAPITokenFile)
			if err != nil {
				return fsm.Error(xerrors.WithStack(err))
			}
			solver := cloudflare.NewDNS01Solver(cloudflare.NewClient(strings.TrimSpace(string(token))))
			manager, err := acmedns.NewManager(cmp.Or(v.ACME.Directory, acmedns.LetsEncryptURL), v.ACME.CacheDir, v.ACME.Email, []string{v.ACME.Domain}, solver)
			if err != nil {
				return fsm.Error(err)
			}
			if err := registry.Register(manager); err != nil {
				return fsm.Error(xerrors.WithStack(err))
			}
			server.TLSConfig = &tls.Config{GetCertificate: manager.GetCertificate}
			go manager.Run(s.ctx)
			s.managers = append(s.managers, manager)
		}
		var middle bon.Middleware
		if v.AccessLog != "" {
			l, ok := accessLogger[v.AccessLog]
			if !ok {
				newLogger, err := NewMiddlewareAccessLog(v.AccessLog)
				if err != nil {
					return fsm.Error(err)
				}
				l = newLogger
				accessLogger[v.AccessLog] = l
			}
			middle = l
		}

		for _, p := range v.path {
			var handler http.Handler
			if p.Root != "" {
				handler = httpserver.SinglePageApplication(p.Root)
			}
			if p.Proxy != "" {
				u, err := url.Parse(p.Proxy)
				if err != nil {
					return fsm.Error(err)
				}
				handler = httputil.NewSingleHostReverseProxy(u)
			}
			if p.GitBackend != nil {
				h, err := httpserver.GitBackend(p.GitBackend.Addr, p.GitBackend.Repo, p.GitBackend.Ref)
				if err != nil {
					return fsm.Error(err)
				}
				handler = h
			}
			switch {
			case p.Redirect != "":
				target := p.Redirect
				status := http.StatusFound
				if p.Status != 0 {
					status = p.Status
				}
				handler = http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
					http.Redirect(w, req, target, status)
				})
			case p.Status != 0:
				status := p.Status
				handler = http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
					w.WriteHeader(status)
				})
			}
			var middlewares []bon.Middleware
			switch {
			case p.DisableAccessLog:
				// アクセスログを出さない (ヘルスチェック用のパスなど)
			case p.AccessLog != "":
				l, ok := accessLogger[p.AccessLog]
				if !ok {
					newLogger, err := NewMiddlewareAccessLog(p.AccessLog)
					if err != nil {
						return fsm.Error(err)
					}
					l = newLogger
					accessLogger[p.AccessLog] = newLogger
				}
				middlewares = append(middlewares, l)
			case middle != nil:
				middlewares = append(middlewares, middle)
			}

			for _, m := range allMethods {
				router.Handle(m, p.Path, handler, middlewares...)
			}
		}
		s.servers = append(s.servers, server)
	}

	if s.config.Metrics != "" {
		server := &http.Server{
			Addr:    s.config.Metrics,
			Handler: promhttp.HandlerFor(registry, promhttp.HandlerOpts{}),
		}
		s.servers = append(s.servers, server)
	}

	if s.config.Pprof != "" {
		router := bon.NewRouter()
		router.Handle(http.MethodGet, "/debug/pprof/*", http.HandlerFunc(pprof.Index))
		router.Handle(http.MethodGet, "/debug/pprof/cmdline", http.HandlerFunc(pprof.Cmdline))
		router.Handle(http.MethodGet, "/debug/pprof/profile", http.HandlerFunc(pprof.Profile))
		router.Handle(http.MethodGet, "/debug/pprof/symbol", http.HandlerFunc(pprof.Symbol))
		router.Handle(http.MethodGet, "/debug/pprof/trace", http.HandlerFunc(pprof.Trace))
		server := &http.Server{
			Addr:    s.config.Pprof,
			Handler: router,
		}
		s.servers = append(s.servers, server)
	}
	if len(s.managers) > 0 {
		return fsm.Next(stateWaitCertificate)
	}
	return fsm.Next(stateStartServer)
}

func (s *SimpleHTTPServer) waitCertificate(_ context.Context) (fsm.State, error) {
	for _, v := range s.managers {
		select {
		case <-v.Ready():
		case <-s.ctx.Done():
			return fsm.Wait()
		}
	}
	if s.ctx.Err() != nil {
		return fsm.Wait()
	}
	return fsm.Next(stateStartServer)
}

func (s *SimpleHTTPServer) startServer(_ context.Context) (fsm.State, error) {
	for _, server := range s.servers {
		go func() {
			logger.Log.Info("Start server", slog.String("addr", server.Addr), slog.Bool("tls", server.TLSConfig != nil))
			var err error
			if server.TLSConfig != nil {
				err = server.ListenAndServeTLS("", "")
			} else {
				err = server.ListenAndServe()
			}
			if err != nil && !errors.Is(err, http.ErrServerClosed) {
				logger.Log.Error("Failed to serve", slog.String("addr", server.Addr), logger.E(err))
			}
		}()
	}
	return fsm.Wait()
}

func (s *SimpleHTTPServer) shutdown(ctx context.Context) (fsm.State, error) {
	if s.cancel != nil {
		s.cancel()
	}
	for _, v := range s.servers {
		if err := v.Shutdown(ctx); err != nil {
			return fsm.Error(err)
		}
	}
	return fsm.Finish()
}

type loggedResponseWriter struct {
	http.ResponseWriter
	http.Hijacker
	http.Flusher

	status int
}

func (w *loggedResponseWriter) WriteHeader(statusCode int) {
	w.status = statusCode
	w.ResponseWriter.WriteHeader(statusCode)
}

func NewMiddlewareAccessLog(p string) (bon.Middleware, error) {
	f, err := os.OpenFile(p, os.O_WRONLY|os.O_APPEND, 0644)
	if err != nil {
		return nil, err
	}

	return func(next http.Handler) http.Handler {
		fn := http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			writer := &loggedResponseWriter{ResponseWriter: w}
			if h, ok := w.(http.Hijacker); ok {
				writer.Hijacker = h
			}
			if f, ok := w.(http.Flusher); ok {
				writer.Flusher = f
			}

			next.ServeHTTP(writer, req)

			contentLength := w.Header().Get("Content-Length")
			var size int
			if contentLength != "" {
				size, _ = strconv.Atoi(contentLength)
			}
			fmt.Fprintf(f, "%s [%s] \"%s %s %s\" %d %d\n", req.RemoteAddr, time.Now().Format(time.RFC3339), req.Method, req.URL.Path, req.Proto, writer.status, size)
		})
		return fn
	}, nil
}
