// Package listener registers "netbird" and "netbird-udp" network types with
// Caddy, enabling listeners bound to the NetBird virtual interface.
//
// Use the address format "netbird/<node>:<port>" (TCP) or
// "netbird-udp/<node>:<port>" (UDP) in Caddyfile listen directives. For example:
//
//	layer4 {
//	    netbird/egress:9080 {
//	        route {
//	            proxy upstream:80
//	        }
//	    }
//	    netbird-udp/egress:9053 {
//	        route {
//	            proxy upstream:53
//	        }
//	    }
//	}
//
// It also registers "netbird-h3", used internally by Caddy for HTTP/3 on
// HTTPS sites bound to a "netbird" address.
package listener

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"sync"
	"time"

	"github.com/caddyserver/caddy/v2"
	"github.com/caddyserver/caddy/v2/modules/caddyhttp"

	"github.com/lixmal/caddy-netbird/app"
)

func init() {
	caddy.RegisterNetwork("netbird", listenNetbirdTCP)
	caddy.RegisterNetwork("netbird-udp", listenNetbirdUDP)
	caddy.RegisterNetwork("netbird-h3", listenNetbirdH3)
	// HTTPS sites bound to netbird/<node> serve HTTP/3 on netbird-h3/<node>.
	caddyhttp.RegisterNetworkHTTP3("netbird", "netbird-h3")
}

// getClientAndPort validates the listener arguments, acquires a managed client
// from a, and starts it. On success the caller owns a ref that must be released
// via ReleaseClient.
func getClientAndPort(ctx context.Context, a *app.App, host, portRange string, portOffset uint) (*app.App, *app.ManagedClient, uint16, error) {
	if portOffset > 0 {
		return nil, nil, 0, errors.New("netbird listener does not support port ranges")
	}

	if a == nil {
		return nil, nil, 0, errors.New("netbird app not provisioned")
	}

	port, err := strconv.ParseUint(portRange, 10, 16)
	if err != nil {
		return nil, nil, 0, fmt.Errorf("parse port %q: %w", portRange, err)
	}

	mc, err := a.GetClient(host)
	if err != nil {
		return nil, nil, 0, fmt.Errorf("get netbird client %q: %w", host, err)
	}

	if err := mc.Start(ctx); err != nil {
		if releaseErr := a.ReleaseClient(host); releaseErr != nil {
			err = errors.Join(err, releaseErr)
		}
		return nil, nil, 0, fmt.Errorf("start netbird client %q: %w", host, err)
	}

	return a, mc, uint16(port), nil
}

// listenNetbirdTCP creates a TCP listener on the NetBird virtual interface.
func listenNetbirdTCP(ctx context.Context, _, host, portRange string, portOffset uint, _ net.ListenConfig) (any, error) {
	a, mc, port, err := getClientAndPort(ctx, app.GlobalApp(), host, portRange, portOffset)
	if err != nil {
		return nil, err
	}

	addr := fmt.Sprintf(":%d", port)
	ln, err := mc.Client().ListenTCP(addr)
	if err != nil {
		if releaseErr := a.ReleaseClient(host); releaseErr != nil {
			err = errors.Join(err, releaseErr)
		}
		return nil, fmt.Errorf("listen TCP on netbird %s%s: %w", host, addr, err)
	}

	return &managedListener{
		Listener: ln,
		app:      a,
		node:     host,
	}, nil
}

// listenNetbirdUDP creates a UDP packet listener on the NetBird virtual interface.
func listenNetbirdUDP(ctx context.Context, _, host, portRange string, portOffset uint, _ net.ListenConfig) (any, error) {
	a, pc, err := openUDP(ctx, app.GlobalApp(), host, portRange, portOffset)
	if err != nil {
		return nil, err
	}

	return &managedPacketConn{
		PacketConn: pc,
		app:        a,
		node:       host,
	}, nil
}

// listenNetbirdH3 creates the UDP socket for HTTP/3 on the NetBird virtual interface.
func listenNetbirdH3(ctx context.Context, _, host, portRange string, portOffset uint, _ net.ListenConfig) (any, error) {
	a, pc, err := openUDP(ctx, app.GlobalApp(), host, portRange, portOffset)
	if err != nil {
		return nil, err
	}

	return &quicPacketConn{
		pc:   pc,
		app:  a,
		node: host,
		port: portRange,
	}, nil
}

// openUDP acquires the node's client from a and listens on the port. On
// success the caller owns a ref that must be released via ReleaseClient on
// the returned app.
func openUDP(ctx context.Context, a *app.App, host, portRange string, portOffset uint) (*app.App, net.PacketConn, error) {
	a, mc, port, err := getClientAndPort(ctx, a, host, portRange, portOffset)
	if err != nil {
		return nil, nil, err
	}

	addr := fmt.Sprintf(":%d", port)
	pc, err := mc.Client().ListenUDP(addr)
	if err != nil {
		if releaseErr := a.ReleaseClient(host); releaseErr != nil {
			err = errors.Join(err, releaseErr)
		}
		return nil, nil, fmt.Errorf("listen UDP on netbird %s%s: %w", host, addr, err)
	}

	return a, pc, nil
}

// managedListener wraps a net.Listener and releases the client reference
// when closed.
type managedListener struct {
	net.Listener
	app       *app.App
	node      string
	closeOnce sync.Once
	closeErr  error
}

// Close closes the underlying listener and releases the client reference.
func (ml *managedListener) Close() error {
	ml.closeOnce.Do(func() {
		ml.closeErr = ml.Listener.Close()
		if err := ml.app.ReleaseClient(ml.node); err != nil {
			ml.closeErr = errors.Join(ml.closeErr, err)
		}
	})
	return ml.closeErr
}

// managedPacketConn wraps a net.PacketConn and releases the client reference
// when closed.
type managedPacketConn struct {
	net.PacketConn
	app       *app.App
	node      string
	closeOnce sync.Once
	closeErr  error
}

// Close closes the underlying packet connection and releases the client reference.
func (mc *managedPacketConn) Close() error {
	mc.closeOnce.Do(func() {
		mc.closeErr = mc.PacketConn.Close()
		if err := mc.app.ReleaseClient(mc.node); err != nil {
			mc.closeErr = errors.Join(mc.closeErr, err)
		}
	})
	return mc.closeErr
}

// quicPacketConn is the UDP socket for HTTP/3. Like [managedPacketConn], it
// releases the client reference when closed.
//
// Caddy keeps QUIC sockets open across config reloads and never asks for a
// new one, but each config runs its own NetBird client and stops it on
// unload. When I/O fails after the config that opened the socket stopped,
// the socket moves itself to the same node's client in the current config,
// so HTTP/3 keeps working after a reload. Deadlines are carried over a move.
type quicPacketConn struct {
	node string
	port string

	// moveMu lets one rebind at a time move the socket, so the port is bound
	// once. It is taken before mu.
	moveMu sync.Mutex

	mu            sync.RWMutex
	pc            net.PacketConn
	app           *app.App
	readDeadline  time.Time
	writeDeadline time.Time
	closed        bool
	closeErr      error
}

func (qc *quicPacketConn) conn() net.PacketConn {
	qc.mu.RLock()
	defer qc.mu.RUnlock()
	return qc.pc
}

// ReadFrom reads from the current socket, moving to the current config's
// client if a reload stopped the old one.
func (qc *quicPacketConn) ReadFrom(b []byte) (int, net.Addr, error) {
	for {
		pc := qc.conn()
		n, addr, err := pc.ReadFrom(b)
		if err == nil {
			return n, addr, nil
		}
		if err := qc.rebind(pc, err); err != nil {
			return n, addr, err
		}
	}
}

// WriteTo writes to the current socket, moving to the current config's
// client if a reload stopped the old one.
func (qc *quicPacketConn) WriteTo(b []byte, addr net.Addr) (int, error) {
	pc := qc.conn()
	n, err := pc.WriteTo(b, addr)
	if err == nil {
		return n, nil
	}
	if err := qc.rebind(pc, err); err != nil {
		return n, err
	}
	return qc.conn().WriteTo(b, addr)
}

// rebind moves the socket from old to the node's client in the current
// config, once the config that opened old has stopped. It returns nil if the
// caller should retry on the new socket, and the error to report otherwise.
func (qc *quicPacketConn) rebind(old net.PacketConn, err error) error {
	// Deadlines are set by the caller, e.g. quic-go when closing its transport.
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return err
	}

	qc.moveMu.Lock()
	defer qc.moveMu.Unlock()

	qc.mu.Lock()
	if qc.closed {
		qc.mu.Unlock()
		return err
	}
	if qc.pc != old {
		// Another goroutine already moved the socket.
		qc.mu.Unlock()
		return nil
	}
	// Only move once the owning config is unloading: before that, the current
	// config may still be starting and could fail to load.
	if !qc.app.Stopped() {
		qc.mu.Unlock()
		return err
	}
	a := app.GlobalApp()
	if a == nil {
		qc.mu.Unlock()
		return err
	}
	// shortcut: only follows nodes the new config already runs (TCP bind,
	// transport or layer4); an h3-only netbird bind still stops on reload.
	if _, ok := a.LookupClient(qc.node); !ok {
		qc.mu.Unlock()
		return err
	}
	// Open without holding mu, so Close and the deadline setters don't wait
	// on the NetBird client. qc.pc can't change meanwhile: moveMu is held.
	qc.mu.Unlock()

	// Bind through a, the app checked above, not whatever GlobalApp is now.
	_, pc, openErr := openUDP(context.Background(), a, qc.node, qc.port, 0)
	if openErr != nil {
		return errors.Join(err, openErr)
	}

	qc.mu.Lock()
	if qc.closed {
		qc.mu.Unlock()
		return errors.Join(err, pc.Close(), a.ReleaseClient(qc.node))
	}
	dlErr := errors.Join(pc.SetReadDeadline(qc.readDeadline), pc.SetWriteDeadline(qc.writeDeadline))
	if dlErr != nil {
		qc.mu.Unlock()
		return errors.Join(err, dlErr, pc.Close(), a.ReleaseClient(qc.node))
	}
	oldApp := qc.app
	qc.pc, qc.app = pc, a
	qc.mu.Unlock()

	// In the background: releasing the ref waits until the old config has
	// stopped all its clients, and the caller may be quic-go's only read loop.
	// Errors are ignored, the old socket belongs to a config that is unloading.
	go func() {
		_ = old.Close()
		_ = oldApp.ReleaseClient(qc.node)
	}()
	return nil
}

// Close closes the current socket and releases its client reference.
func (qc *quicPacketConn) Close() error {
	qc.mu.Lock()
	defer qc.mu.Unlock()

	if qc.closed {
		return qc.closeErr
	}
	qc.closed = true
	qc.closeErr = qc.pc.Close()
	if err := qc.app.ReleaseClient(qc.node); err != nil {
		qc.closeErr = errors.Join(qc.closeErr, err)
	}
	return qc.closeErr
}

// LocalAddr returns the current socket's local address.
func (qc *quicPacketConn) LocalAddr() net.Addr {
	return qc.conn().LocalAddr()
}

// SetDeadline sets the read and write deadlines, kept across moves.
func (qc *quicPacketConn) SetDeadline(t time.Time) error {
	qc.mu.Lock()
	defer qc.mu.Unlock()
	qc.readDeadline, qc.writeDeadline = t, t
	return qc.pc.SetDeadline(t)
}

// SetReadDeadline sets the read deadline, kept across moves.
func (qc *quicPacketConn) SetReadDeadline(t time.Time) error {
	qc.mu.Lock()
	defer qc.mu.Unlock()
	qc.readDeadline = t
	return qc.pc.SetReadDeadline(t)
}

// SetWriteDeadline sets the write deadline, kept across moves.
func (qc *quicPacketConn) SetWriteDeadline(t time.Time) error {
	qc.mu.Lock()
	defer qc.mu.Unlock()
	qc.writeDeadline = t
	return qc.pc.SetWriteDeadline(t)
}

// interface guards
var (
	_ io.Closer      = (*managedListener)(nil)
	_ io.Closer      = (*managedPacketConn)(nil)
	_ net.PacketConn = (*quicPacketConn)(nil)
)
