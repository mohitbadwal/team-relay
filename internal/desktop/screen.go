package desktop

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strconv"
	"time"
)

// screenTunnel joins the app's own encrypted connection to the relay, so the
// device credential stays in this helper. It runs until either end closes or
// the app closes stdin, and prints one JSON line once the relay has accepted.
//
//	REQUEST_ID       viewer: prints a loopback port for the app to connect to
//	REQUEST_ID PORT  sharer: connects to the app's listener when a viewer arrives
func (a app) screenTunnel(args []string, in io.Reader, out io.Writer) error {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		defer cancel()
		_, _ = io.Copy(io.Discard, in)
	}()
	fail := func(err error) error {
		if encodeErr := json.NewEncoder(out).Encode(map[string]any{"ok": false, "error": err.Error()}); encodeErr != nil {
			return encodeErr
		}
		return ErrReported
	}
	if len(args) != 1 && len(args) != 2 {
		return fail(errors.New("screen-tunnel requires a request ID and, when sharing, a port"))
	}
	relay, err := a.relay()
	if err != nil {
		return fail(err)
	}
	remote, err := relay.ScreenTunnel(ctx, args[0])
	if err != nil {
		return fail(err)
	}
	defer remote.Close()
	return joinScreenTunnel(ctx, remote, args[1:], out, fail)
}

func joinScreenTunnel(ctx context.Context, remote net.Conn, sharerPort []string, out io.Writer, fail func(error) error) error {
	var local net.Conn
	first := make([]byte, 32<<10)
	count := 0
	if len(sharerPort) == 1 {
		port, err := strconv.ParseUint(sharerPort[0], 10, 16)
		if err != nil || port == 0 {
			return fail(errors.New("invalid screen-share port"))
		}
		if err := json.NewEncoder(out).Encode(map[string]any{"ok": true, "data": map[string]any{}}); err != nil {
			return err
		}
		// The viewer speaks first. Until then there is nobody to connect.
		if count, err = remote.Read(first); err != nil {
			return nil
		}
		dialer := net.Dialer{Timeout: 5 * time.Second}
		if local, err = dialer.DialContext(ctx, "tcp", net.JoinHostPort("127.0.0.1", sharerPort[0])); err != nil {
			return nil
		}
	} else {
		listener, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			return fail(err)
		}
		defer listener.Close()
		_ = listener.(*net.TCPListener).SetDeadline(time.Now().Add(15 * time.Second))
		if err := json.NewEncoder(out).Encode(map[string]any{"ok": true, "data": map[string]any{"port": listener.Addr().(*net.TCPAddr).Port}}); err != nil {
			return err
		}
		if local, err = listener.Accept(); err != nil {
			return nil
		}
		listener.Close()
	}
	defer local.Close()
	// Large hidden buffers here would only add delay to live video.
	_ = local.(*net.TCPConn).SetReadBuffer(128 << 10)
	if _, err := local.Write(first[:count]); err != nil {
		return nil
	}
	done := make(chan struct{}, 2)
	copyAll := func(to, from net.Conn) { _, _ = io.Copy(to, from); done <- struct{}{} }
	go copyAll(local, remote)
	go copyAll(remote, local)
	select {
	case <-done:
	case <-ctx.Done():
	}
	return nil
}
