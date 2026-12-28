package main

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"net/http"
	"os"
	"slices"
	"strconv"

	"github.com/google/go-containerregistry/pkg/name"
	"github.com/google/go-containerregistry/pkg/v1/remote"
	"github.com/google/go-containerregistry/pkg/v1/remote/transport"
	"go.f110.dev/xerrors"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"

	"go.f110.dev/mono/go/build/api"
	"go.f110.dev/mono/go/cli"
	"go.f110.dev/mono/go/logger"
)

// binaryTagGC deletes the tags of the old binaries which Build pushed.
// The tag which Build pushes is the ID of the task. Once the tag is deleted, the registry removes the manifest.
type binaryTagGC struct {
	buildClient api.APIClient
	keep        int
	insecure    bool
	dryRun      bool
}

func newBinaryTagGC(buildClient api.APIClient, keep int, insecure, dryRun bool) (*binaryTagGC, error) {
	if keep < 1 {
		return nil, xerrors.Definef("the number of the generations to keep must be greater than 0: %d", keep).WithStack()
	}
	return &binaryTagGC{buildClient: buildClient, keep: keep, insecure: insecure, dryRun: dryRun}, nil
}

func (gc *binaryTagGC) Run(ctx context.Context) error {
	res, err := gc.buildClient.ListArtifactRepositories(ctx, api.RequestListArtifactRepositories_builder{Type: new(api.ArtifactType_ARTIFACT_TYPE_BINARY)}.Build())
	if err != nil {
		return xerrors.WithStack(err)
	}

	var nameOpts []name.Option
	if gc.insecure {
		nameOpts = append(nameOpts, name.Insecure)
	}
	for _, v := range res.GetRepositories() {
		repo, err := name.NewRepository(v, nameOpts...)
		if err != nil {
			return xerrors.WithStack(err)
		}
		tagNames, err := remote.List(repo, remote.WithContext(ctx))
		if err != nil {
			if isNotFound(err) {
				continue
			}
			return xerrors.WithStack(err)
		}

		tags := make(map[int]string)
		latestTasks := make(map[string]int)
		for _, tag := range tagNames {
			id, err := strconv.Atoi(tag)
			if err != nil || strconv.Itoa(id) != tag {
				continue
			}
			desc, err := remote.Head(repo.Tag(tag), remote.WithContext(ctx))
			if err != nil {
				if isNotFound(err) {
					continue
				}
				return xerrors.WithStack(err)
			}
			digest := desc.Digest.String()
			tags[id] = digest

			// Build does not push the binary whose content has already been stored, so the latest task may be newer than the tag.
			latest, err := gc.buildClient.GetLatestArtifact(ctx, api.RequestGetLatestArtifact_builder{Repository: new(v), Reference: new(digest)}.Build())
			switch {
			case err == nil:
				latestTasks[digest] = int(latest.GetArtifact().GetTaskId())
			case status.Code(err) != codes.NotFound:
				return xerrors.WithStack(err)
			}
		}

		for _, id := range deletableTags(tags, latestTasks, gc.keep) {
			tag := strconv.Itoa(id)
			if gc.dryRun {
				logger.Log.Info("Delete the tag (dry run)", slog.String("repository", v), slog.String("tag", tag), slog.String("digest", tags[id]))
				continue
			}
			if err := remote.Delete(repo.Tag(tag), remote.WithContext(ctx)); err != nil && !isNotFound(err) {
				return xerrors.WithStack(err)
			}
			logger.Log.Info("Deleted the tag", slog.String("repository", v), slog.String("tag", tag), slog.String("digest", tags[id]))
		}
	}
	return nil
}

func BinaryTagGC() error {
	var buildAPI string
	var keep int
	var registryInsecure, dryRun bool
	cmd := &cli.Command{
		Use: "binary-tag-gc",
		Run: func(ctx context.Context, _ *cli.Command, _ []string) error {
			conn, err := grpc.NewClient(buildAPI, grpc.WithTransportCredentials(insecure.NewCredentials()))
			if err != nil {
				return xerrors.WithStack(err)
			}
			defer conn.Close()
			gc, err := newBinaryTagGC(api.NewAPIClient(conn), keep, registryInsecure, dryRun)
			if err != nil {
				return err
			}
			return gc.Run(ctx)
		},
	}
	fs := cmd.Flags()
	fs.String("build-api", "The address of the API of Build").Var(&buildAPI).Required()
	fs.Int("keep", "The number of the generations to keep in each repository").Var(&keep).Default(1)
	fs.Bool("registry-insecure", "Access the registry over plain HTTP").Var(&registryInsecure)
	fs.Bool("dry-run", "Show the tags which will be deleted without deleting").Var(&dryRun)

	return cmd.Execute(os.Args)
}

func main() {
	if err := BinaryTagGC(); err != nil {
		fmt.Fprintf(os.Stderr, "%+v\n", err)
		os.Exit(1)
	}
}

// deletableTags returns the tags which can be deleted from tags (the map of the task ID tag to the digest) in ascending order.
// The generation is the digest. The generations are ordered by the latest task which produced the digest, and all tags of
// the latest keep generations are kept. The digest which is not in latestTasks is ordered by the tag.
func deletableTags(tags map[int]string, latestTasks map[string]int, keep int) []int {
	generations := make(map[string]int)
	for id, digest := range tags {
		generations[digest] = max(generations[digest], id, latestTasks[digest])
	}
	digests := slices.SortedFunc(maps.Keys(generations), func(a, b string) int { return cmp.Compare(generations[b], generations[a]) })
	kept := digests[:min(keep, len(digests))]

	var result []int
	for id, digest := range tags {
		if !slices.Contains(kept, digest) {
			result = append(result, id)
		}
	}
	slices.Sort(result)
	return result
}

func isNotFound(err error) bool {
	var terr *transport.Error
	return errors.As(err, &terr) && terr.StatusCode == http.StatusNotFound
}
