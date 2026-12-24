package fsm

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestFSM(t *testing.T) {
	const (
		initState State = iota
		shuttingDownState
	)

	t.Run("Normal", func(t *testing.T) {
		l := NewFSM(map[State]StateFunc{
			initState: func(_ context.Context) (State, error) {
				return Next(shuttingDownState)
			},
			shuttingDownState: func(_ context.Context) (State, error) {
				return Finish()
			},
		}, initState, shuttingDownState)
		err := l.Loop()
		require.NoError(t, err)
	})

	t.Run("Wait", func(t *testing.T) {
		ch := make(chan struct{})
		shutDown := false

		l := NewFSM(map[State]StateFunc{
			initState: func(_ context.Context) (State, error) {
				defer func() { close(ch) }()
				return Wait()
			},
			shuttingDownState: func(_ context.Context) (State, error) {
				shutDown = true
				return Finish()
			},
		}, initState, shuttingDownState)

		ctx, cancel := context.WithCancel(context.Background())
		go func() {
			select {
			case <-ch:
				cancel()
			}
		}()
		err := l.LoopContext(ctx)
		require.NoError(t, err)
		assert.True(t, shutDown)
	})

	t.Run("Error", func(t *testing.T) {
		l := NewFSM(map[State]StateFunc{
			initState: func(_ context.Context) (State, error) {
				return Error(errors.New("init error"))
			},
			shuttingDownState: func(_ context.Context) (State, error) {
				t.Log("shutting down")
				return Finish()
			},
		}, initState, shuttingDownState)
		err := l.Loop()
		require.Error(t, err)
		assert.EqualError(t, err, "init error")
	})

	t.Run("ErrorAtCloseState", func(t *testing.T) {
		l := NewFSM(map[State]StateFunc{
			initState: func(_ context.Context) (State, error) {
				return Error(errors.New("init error"))
			},
			shuttingDownState: func(_ context.Context) (State, error) {
				return Error(errors.New("shutting down error"))
			},
		}, initState, shuttingDownState)

		err := l.Loop()
		require.Error(t, err)
		assert.EqualError(t, err, "shutting down error")
	})

	t.Run("ContextAtCloseState", func(t *testing.T) {
		ch := make(chan struct{})

		l := NewFSM(map[State]StateFunc{
			initState: func(_ context.Context) (State, error) {
				defer func() { close(ch) }()
				return Wait()
			},
			shuttingDownState: func(ctx context.Context) (State, error) {
				assert.NoError(t, ctx.Err())
				return Finish()
			},
		}, initState, shuttingDownState)
		l.CloseContext = func() (context.Context, context.CancelFunc) { return context.Background(), nil }

		ctx, cancel := context.WithCancel(context.Background())
		go func() {
			select {
			case <-ch:
				cancel()
			}
		}()
		err := l.LoopContext(ctx)
		require.NoError(t, err)
	})

	t.Run("CloseStateWaitsForRunningState", func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		finished := false

		l := NewFSM(map[State]StateFunc{
			initState: func(ctx context.Context) (State, error) {
				cancel()
				<-ctx.Done()
				time.Sleep(50 * time.Millisecond)
				finished = true
				return Wait()
			},
			shuttingDownState: func(_ context.Context) (State, error) {
				assert.True(t, finished)
				return Finish()
			},
		}, initState, shuttingDownState)
		err := l.LoopContext(ctx)
		require.NoError(t, err)
	})

	t.Run("ShutdownWhileRunning", func(t *testing.T) {
		started := make(chan struct{})

		l := NewFSM(map[State]StateFunc{
			initState: func(ctx context.Context) (State, error) {
				close(started)
				<-ctx.Done()
				return Wait()
			},
			shuttingDownState: func(ctx context.Context) (State, error) {
				assert.NoError(t, ctx.Err())
				return Finish()
			},
		}, initState, shuttingDownState)
		l.CloseContext = func() (context.Context, context.CancelFunc) { return context.WithCancel(context.Background()) }
		go func() {
			<-started
			l.Shutdown()
		}()
		err := l.Loop()
		require.NoError(t, err)
	})

	t.Run("ShutdownInStateFunc", func(t *testing.T) {
		const nextState = shuttingDownState + 1
		shutDown := false

		var l *FSM
		l = NewFSM(map[State]StateFunc{
			initState: func(_ context.Context) (State, error) {
				l.Shutdown()
				l.Shutdown()
				return Next(nextState)
			},
			nextState: func(_ context.Context) (State, error) {
				t.Error("the next state must not be executed after the shutdown is requested")
				return Wait()
			},
			shuttingDownState: func(_ context.Context) (State, error) {
				shutDown = true
				return Finish()
			},
		}, initState, shuttingDownState)
		err := l.Loop()
		require.NoError(t, err)
		assert.True(t, shutDown)
		l.Shutdown()
	})

	t.Run("NextOfCloseState", func(t *testing.T) {
		const cleanupState = shuttingDownState + 1
		cleanedUp := false

		ctx, cancel := context.WithCancel(context.Background())
		l := NewFSM(map[State]StateFunc{
			initState: func(_ context.Context) (State, error) {
				cancel()
				return Wait()
			},
			shuttingDownState: func(_ context.Context) (State, error) {
				return Next(cleanupState)
			},
			cleanupState: func(_ context.Context) (State, error) {
				cleanedUp = true
				return Finish()
			},
		}, initState, shuttingDownState)
		err := l.LoopContext(ctx)
		require.NoError(t, err)
		assert.True(t, cleanedUp)
	})
}
