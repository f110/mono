package fsm

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"slices"

	"go.f110.dev/xerrors"
)

type State int
type StateFunc func(context.Context) (State, error)

const (
	UnknownState State = -255
	WaitState    State = -254
	CloseState   State = -253
)

var (
	ErrUnrecognizedState = xerrors.Define("unrecognized state")
)

type FSM struct {
	// CloseContext allows to specify the context when entering the close state.
	// If not specify CloseContext, then entering the close state will be used same context.
	CloseContext func() (context.Context, context.CancelFunc)
	// DisableErrorOutput allows to disable writing the error to stderr.
	DisableErrorOutput bool

	funcs       map[State]StateFunc
	initState   State
	closeState  State
	shutdownCtx context.Context
	shutdown    context.CancelFunc
}

func NewFSM(funcs map[State]StateFunc, initState, closeState State) *FSM {
	ctx, cancel := context.WithCancel(context.Background())
	return &FSM{
		funcs:       funcs,
		initState:   initState,
		closeState:  closeState,
		shutdownCtx: ctx,
		shutdown:    cancel,
	}
}

func Next(state State) (State, error) {
	return state, nil
}

func Error(err error) (State, error) {
	return UnknownState, err
}

func Finish() (State, error) {
	return CloseState, nil
}

func Wait() (State, error) {
	return WaitState, nil
}

// SignalHandling handles specifying signal.
// Deprecated.
func (f *FSM) SignalHandling(signals ...os.Signal) {
	signalCh := make(chan os.Signal, 1)
	signal.Notify(signalCh, signals...)

	go func() {
		for sig := range signalCh {
			if slices.Contains(signals, sig) {
				f.Shutdown()
				return
			}
		}
	}()
}

// Shutdown requests to enter the close state by cancelling the context of the running state function.
// It doesn't wait for the close state, so that a state function can call it.
func (f *FSM) Shutdown() {
	f.shutdown()
}

// LoopContext executes the state functions one by one in the calling goroutine.
// When ctx is cancelled or Shutdown is called, the context of the state functions is cancelled and the close state is
// entered after the running state function returns. Therefore, a state function which blocks has to return when its
// context is cancelled.
func (f *FSM) LoopContext(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	defer context.AfterFunc(f.shutdownCtx, cancel)()

	var lastErr error
	closing := false
	state := f.initState
	for {
		if !closing && state == f.closeState {
			closing = true
			if f.CloseContext != nil {
				closeCtx, closeCancel := f.CloseContext()
				if closeCancel != nil {
					defer closeCancel()
				}
				ctx = closeCtx
			}
		}

		fn, ok := f.funcs[state]
		if !ok {
			return ErrUnrecognizedState
		}
		next, err := fn(ctx)
		switch {
		case err != nil:
			if !f.DisableErrorOutput {
				fmt.Fprintf(os.Stderr, "%+v\n", err)
			}
			if closing {
				return err
			}
			lastErr = err
			state = f.closeState
		case next == CloseState:
			return lastErr
		case next > 0:
			state = next
		case closing:
			return lastErr
		default:
			<-ctx.Done()
		}
		if !closing && (ctx.Err() != nil || f.shutdownCtx.Err() != nil) {
			state = f.closeState
		}
	}
}

// Loop is LoopContext without the cancellation by the caller.
func (f *FSM) Loop() error {
	return f.LoopContext(context.Background())
}
