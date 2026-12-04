package main

import (
	"context"
	"fmt"
	"os"

	"go.f110.dev/xerrors"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"

	"go.f110.dev/mono/go/build/api"
	"go.f110.dev/mono/go/build/artifactupdater"
	"go.f110.dev/mono/go/build/componentconfig"
	"go.f110.dev/mono/go/cli"
	githubutil "go.f110.dev/mono/go/github"
)

func artifactUpdater(args []string) error {
	var confPath string
	cmd := &cli.Command{
		Use: "build-artifact-updater",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			conf, err := componentconfig.ReadArtifactUpdater(confPath)
			if err != nil {
				return err
			}
			var tokenSource artifactupdater.TokenSource
			if conf.GitHub != nil {
				app, err := githubutil.NewApp(conf.GitHub.AppID, conf.GitHub.InstallationID, conf.GitHub.PrivateKeyFile)
				if err != nil {
					return err
				}
				tokenSource = app
			}
			conn, err := grpc.NewClient(conf.BuildAPI, grpc.WithTransportCredentials(insecure.NewCredentials()))
			if err != nil {
				return xerrors.WithStack(err)
			}
			defer conn.Close()
			registry, err := artifactupdater.NewORASRegistry(conf.ArtifactRegistryInsecure)
			if err != nil {
				return err
			}

			u := artifactupdater.NewUpdater(conf.AuthorName, conf.AuthorEmail, tokenSource, api.NewAPIClient(conn), registry)
			return u.Run(ctx, conf.NATS.URL, conf.NATS.StreamName, conf.NATS.Subject, conf.NATS.ConsumerName)
		},
	}
	cmd.Flags().String("config", "Path of the configuration file").Var(&confPath).Required()

	return cmd.Execute(args)
}

func main() {
	if err := artifactUpdater(os.Args); err != nil {
		fmt.Fprintf(os.Stderr, "%+v\n", err)
		os.Exit(1)
	}
}
