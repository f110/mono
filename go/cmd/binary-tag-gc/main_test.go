package main

import (
	"context"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"

	"github.com/google/go-containerregistry/pkg/crane"
	"github.com/google/go-containerregistry/pkg/registry"
	"github.com/google/go-containerregistry/pkg/v1/random"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"go.f110.dev/mono/go/build/api"
	"go.f110.dev/mono/go/build/model"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/testing/assertion"
)

func TestDeletableTags(t *testing.T) {
	defaultTags := map[int]string{2: "sha256:2", 9: "sha256:9", 10: "sha256:10", 11: "sha256:11"}
	cases := []struct {
		name        string
		tags        map[int]string
		latestTasks map[string]int
		keep        int
		want        []int
	}{
		{
			name: "keep the latest",
			tags: defaultTags,
			keep: 1,
			want: []int{2, 9, 10},
		},
		{
			name: "keep some generations",
			tags: defaultTags,
			keep: 3,
			want: []int{2},
		},
		{
			name:        "the latest task produced the old digest",
			tags:        defaultTags,
			latestTasks: map[string]int{"sha256:2": 12, "sha256:9": 9, "sha256:10": 10, "sha256:11": 11},
			keep:        2,
			want:        []int{9, 10},
		},
		{
			name: "the tags of the same digest are one generation",
			tags: map[int]string{1: "sha256:1", 2: "sha256:2", 3: "sha256:3", 4: "sha256:3"},
			keep: 2,
			want: []int{1},
		},
		{
			name: "fewer generations than keep",
			tags: map[int]string{1: "sha256:1", 2: "sha256:2"},
			keep: 3,
		},
		{
			name: "no tags",
			keep: 1,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			assertion.Equal(t, tc.want, deletableTags(tc.tags, tc.latestTasks, tc.keep))
		})
	}
}

func TestBinaryTagGC(t *testing.T) {
	assertion.MustNoError(t, logger.Init())

	cases := []struct {
		name string
		// contents is the contents of the binaries by the tag.
		contents map[string]string
		// latestTasks is the latest task which produced the content. The content without the task is not recorded in Build.
		latestTasks map[string]int32
		keep        int
		dryRun      bool
		want        []string
	}{
		{
			name:        "keep the latest",
			contents:    map[string]string{"8": "a", "9": "b", "10": "c", "latest": "d"},
			latestTasks: map[string]int32{"a": 8, "b": 9, "c": 10},
			keep:        1,
			want:        []string{"10", "latest"},
		},
		{
			name:        "keep two generations",
			contents:    map[string]string{"8": "a", "9": "b", "10": "c", "latest": "d"},
			latestTasks: map[string]int32{"a": 8, "b": 9, "c": 10},
			keep:        2,
			want:        []string{"10", "9", "latest"},
		},
		{
			name:        "dry run",
			contents:    map[string]string{"8": "a", "9": "b", "10": "c", "latest": "d"},
			latestTasks: map[string]int32{"a": 8, "b": 9, "c": 10},
			keep:        1,
			dryRun:      true,
			want:        []string{"10", "8", "9", "latest"},
		},
		{
			name:        "the latest task produced the same content as the old task",
			contents:    map[string]string{"1": "a", "2": "b"},
			latestTasks: map[string]int32{"a": 3, "b": 2},
			keep:        1,
			want:        []string{"1"},
		},
		{
			name:        "the latest binary is not recorded in Build yet",
			contents:    map[string]string{"1": "a", "2": "b"},
			latestTasks: map[string]int32{"a": 1},
			keep:        1,
			want:        []string{"2"},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := httptest.NewServer(registry.New())
			t.Cleanup(s.Close)
			host := strings.TrimPrefix(s.URL, "http://")
			binaryRepo := host + "/tools/jj-trailer"
			imageRepo := host + "/build/build"
			latestTasks := make(map[string]int32)
			for tag, content := range tc.contents {
				digest := pushRandomImage(t, binaryRepo+":"+tag)
				if taskID, ok := tc.latestTasks[content]; ok {
					latestTasks[digest] = taskID
				}
			}
			pushRandomImage(t, imageRepo+":1")
			pushRandomImage(t, imageRepo+":2")

			buildClient := &fakeBuildClient{
				repositories: map[api.ArtifactType][]string{
					api.ArtifactType_ARTIFACT_TYPE_CONTAINER_IMAGE: {imageRepo},
					api.ArtifactType_ARTIFACT_TYPE_BINARY:          {host + "/tools/deleted", binaryRepo},
				},
				latestTasks: map[string]map[string]int32{binaryRepo: latestTasks},
			}
			gc, err := newBinaryTagGC(buildClient, tc.keep, true, tc.dryRun)
			assertion.MustNoError(t, err)
			assertion.MustNoError(t, gc.Run(context.Background()))

			tags, err := crane.ListTags(binaryRepo)
			assertion.MustNoError(t, err)
			slices.Sort(tags)
			assertion.Equal(t, tc.want, tags)
			tags, err = crane.ListTags(imageRepo)
			assertion.MustNoError(t, err)
			slices.Sort(tags)
			assertion.Equal(t, []string{"1", "2"}, tags)
		})
	}

	t.Run("keep nothing is rejected", func(t *testing.T) {
		_, err := newBinaryTagGC(&fakeBuildClient{}, 0, true, false)
		assertion.Error(t, err)
	})
}

type fakeBuildClient struct {
	api.APIClient
	repositories map[api.ArtifactType][]string
	// latestTasks is the latest task by the repository and the digest.
	latestTasks map[string]map[string]int32
}

func (f *fakeBuildClient) ListArtifactRepositories(_ context.Context, in *api.RequestListArtifactRepositories, _ ...grpc.CallOption) (*api.ResponseListArtifactRepositories, error) {
	return api.ResponseListArtifactRepositories_builder{Repositories: f.repositories[in.GetType()]}.Build(), nil
}

func (f *fakeBuildClient) GetLatestArtifact(_ context.Context, in *api.RequestGetLatestArtifact, _ ...grpc.CallOption) (*api.ResponseGetLatestArtifact, error) {
	taskID, ok := f.latestTasks[in.GetRepository()][in.GetReference()]
	if !ok {
		return nil, status.Error(codes.NotFound, "artifact is not found")
	}
	return api.ResponseGetLatestArtifact_builder{Artifact: model.Artifact_builder{TaskId: new(taskID)}.Build()}.Build(), nil
}

func pushRandomImage(t *testing.T, ref string) string {
	img, err := random.Image(64, 1)
	assertion.MustNoError(t, err)
	assertion.MustNoError(t, crane.Push(img, ref))
	digest, err := img.Digest()
	assertion.MustNoError(t, err)
	return digest.String()
}
