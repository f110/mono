package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"go.f110.dev/xerrors"
	"golang.org/x/oauth2"

	"go.f110.dev/mono/go/cli"
	"go.f110.dev/mono/go/dropbox"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/sakuraai"
	"go.f110.dev/mono/go/scanfiler"
)

func scanfilerLogin(rootCmd *cli.Command, configPath *string) {
	cmd := &cli.Command{
		Use:   "login",
		Short: "Authorize the access to Dropbox",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			conf, err := scanfiler.LoadConfig(*configPath)
			if err != nil {
				return err
			}
			oauth2Conf := dropbox.OAuth2Config(conf.Dropbox.AppKey)
			verifier := oauth2.GenerateVerifier()
			fmt.Println("Open the URL and paste the authorization code.")
			fmt.Println(oauth2Conf.AuthCodeURL("", oauth2.S256ChallengeOption(verifier), oauth2.SetAuthURLParam("token_access_type", "offline")))
			fmt.Print("Code: ")
			code, err := bufio.NewReader(os.Stdin).ReadString('\n')
			if err != nil {
				return xerrors.WithStack(err)
			}
			token, err := oauth2Conf.Exchange(ctx, strings.TrimSpace(code), oauth2.VerifierOption(verifier))
			if err != nil {
				return xerrors.WithStack(err)
			}
			b, err := json.Marshal(token)
			if err != nil {
				return xerrors.WithStack(err)
			}
			if err := os.MkdirAll(filepath.Dir(conf.Dropbox.TokenFile), 0700); err != nil {
				return xerrors.WithStack(err)
			}
			if err := os.WriteFile(conf.Dropbox.TokenFile, b, 0600); err != nil {
				return xerrors.WithStack(err)
			}
			fmt.Printf("Saved the token to %s\n", conf.Dropbox.TokenFile)
			return nil
		},
	}
	rootCmd.AddCommand(cmd)
}

func scanfilerRun(rootCmd *cli.Command, configPath *string) {
	dryRun := false
	cmd := &cli.Command{
		Use:   "run",
		Short: "Organize the files in the watch folder",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			home, err := os.UserHomeDir()
			if err != nil {
				return xerrors.WithStack(err)
			}
			lockPath := filepath.Join(home, ".config/scanfiler/run.lock")
			if err := os.MkdirAll(filepath.Dir(lockPath), 0700); err != nil {
				return xerrors.WithStack(err)
			}
			lock, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0600)
			if err != nil {
				return xerrors.WithStack(err)
			}
			defer lock.Close()
			if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); errors.Is(err, syscall.EWOULDBLOCK) {
				logger.Log.Info("Another process is running")
				return nil
			} else if err != nil {
				return xerrors.WithStack(err)
			}

			f, err := newFiler(ctx, *configPath, "")
			if err != nil {
				return err
			}
			return f.Run(ctx, dryRun)
		},
	}
	cmd.Flags().Bool("dry-run", "Decide the names without writing to Dropbox").Var(&dryRun)
	rootCmd.AddCommand(cmd)
}

func scanfilerEval(rootCmd *cli.Command, configPath *string) {
	model := ""
	limit := 0
	cmd := &cli.Command{
		Use:   "eval",
		Short: "Evaluate the accuracy with the archived files",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			f, err := newFiler(ctx, *configPath, model)
			if err != nil {
				return err
			}
			return f.Eval(ctx, limit, os.Stdout)
		},
	}
	cmd.Flags().String("model", "Model name. If not specified, use the model in the config").Var(&model)
	cmd.Flags().Int("limit", "Maximum number of the files. 0 means no limit").Var(&limit)
	rootCmd.AddCommand(cmd)
}

func newFiler(ctx context.Context, configPath, model string) (*scanfiler.Filer, error) {
	conf, err := scanfiler.LoadConfig(configPath)
	if err != nil {
		return nil, err
	}
	if model != "" {
		conf.Sakura.Model = model
	}
	b, err := os.ReadFile(conf.Dropbox.TokenFile)
	if err != nil {
		return nil, xerrors.WithMessage(err, "run scanfiler login first")
	}
	token := &oauth2.Token{}
	if err := json.Unmarshal(b, token); err != nil {
		return nil, xerrors.WithStack(err)
	}
	httpClient := dropbox.OAuth2Config(conf.Dropbox.AppKey).Client(ctx, token)
	return scanfiler.NewFiler(dropbox.NewClient(httpClient), sakuraai.NewClient(conf.Sakura.APIKey), conf)
}

func scanfilerCmd() error {
	home, err := os.UserHomeDir()
	if err != nil {
		return xerrors.WithStack(err)
	}
	configPath := filepath.Join(home, ".config/scanfiler/config.cue")
	cmd := &cli.Command{Use: "scanfiler"}
	cmd.Flags().String("config", "Path to the config file").Var(&configPath).Default(configPath)
	scanfilerLogin(cmd, &configPath)
	scanfilerRun(cmd, &configPath)
	scanfilerEval(cmd, &configPath)

	return cmd.Execute(os.Args)
}

func main() {
	if err := scanfilerCmd(); err != nil {
		fmt.Fprintf(os.Stderr, "%+v\n", err)
		os.Exit(1)
	}
}
