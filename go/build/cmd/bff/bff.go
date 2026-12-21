package bff

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"sync"

	"go.f110.dev/xerrors"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"

	"go.f110.dev/mono/go/build/api"
	"go.f110.dev/mono/go/build/internal/bff"
	"go.f110.dev/mono/go/build/internal/componentconfig"
	"go.f110.dev/mono/go/cli"
	"go.f110.dev/mono/go/git/api"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/storage"
)

func bffCmd(ctx context.Context, conf *componentconfig.BFF) error {
	secretAccessKey, err := conf.LogStorage.SecretAccessKey()
	if err != nil {
		return err
	}

	conn, err := grpc.NewClient(conf.API, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return xerrors.WithStack(err)
	}
	apiClient := api.NewAPIClient(conn)

	var gitDataClient gitapi.GitDataClient
	if conf.GitDataServiceURL != "" {
		gitDataConn, err := grpc.NewClient(conf.GitDataServiceURL, grpc.WithTransportCredentials(insecure.NewCredentials()))
		if err != nil {
			return xerrors.WithStack(err)
		}
		gitDataClient = gitapi.NewGitDataClient(gitDataConn)
		logger.Log.Info("Use git-data-service", slog.String("addr", conf.GitDataServiceURL))
	}

	s3Opt := storage.NewS3OptionToExternal(conf.LogStorage.Endpoint, conf.LogStorage.Region, conf.LogStorage.AccessKey, secretAccessKey)
	s3Opt.PathStyle = true
	b := bff.NewBFF(conf.Addr, conn, apiClient, gitDataClient, conf.LogStorage.Bucket, s3Opt, conf.Assets)
	go func() {
		<-ctx.Done()
		b.Shutdown(context.Background())
	}()

	var wg sync.WaitGroup
	wg.Go(func() {

		logger.Log.Info("Listen", slog.String("addr", conf.Addr))
		if err := b.Start(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Log.Error("Error", logger.E(err))
			return
		}
	})

	wg.Wait()
	return nil
}

func AddCommand(rootCmd *cli.Command) {
	var confPath string
	cmd := &cli.Command{
		Use: "bff",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			conf, err := componentconfig.ReadBFF(confPath)
			if err != nil {
				return err
			}
			return bffCmd(ctx, conf)
		},
	}
	cmd.Flags().String("config", "Path of the configuration file").Var(&confPath).Required()

	rootCmd.AddCommand(cmd)
}
