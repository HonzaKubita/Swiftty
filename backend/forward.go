package main

import (
	"errors"
	"io"
	"net"
	"strconv"
	"sync"
	"time"
)

const (
	// How long a connection the app asked for may take to be made.
	dialPatience = 10 * time.Second
	// How much of a forwarded connection is read at a time.
	forwardChunk = 32 << 10
	// How far a forwarded connection may run ahead of the app: what was sent to the app
	// and not yet taken there (see stream.took). Past it, reading the connection waits.
	forwardWindow = 1 << 20
)

// stream is one TCP connection made on this machine for the app: a tab that runs no
// program, whose output is what the connection's other end sends and whose typing is
// what the app has for it. This is how a port of this machine is reached from the app's:
// the app listens there, and asks for one stream per connection it accepts.
//
// Neither side runs ahead of the other without bound. What the app sends waits here
// until the connection has taken it, and the app is told how much that was ("took"), so
// it knows when to send more. What the connection sends goes to the app up to
// forwardWindow ahead of what the app says it has passed on.
type stream struct {
	conn net.Conn
	tab  *backend

	mu      sync.Mutex
	changed *sync.Cond
	waiting [][]byte // for the connection; a nil piece is the end of what the app sends
	ahead   int      // sent to the app and not yet taken there
	closed  bool
}

// dial makes the connection a new tab was opened for, and answers when it is made.
func (b *backend) dial(r request) {
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(r.Host, strconv.Itoa(r.Port)), dialPatience)
	if err != nil {
		b.reply(r.ID, refused(reason(err)))
		return
	}
	s := &stream{conn: conn, tab: b}
	s.changed = sync.NewCond(&s.mu)
	b.mu.Lock()
	if b.gone.Load() {
		// The app gave up on it meanwhile.
		b.mu.Unlock()
		conn.Close()
		return
	}
	b.stream = s
	b.reply(r.ID, message{Result: "connected"})
	b.mu.Unlock()
	go s.read()
	go s.write()
}

// read sends the app what the connection's other end sends, until that ends.
func (s *stream) read() {
	buffer := make([]byte, forwardChunk)
	for {
		s.mu.Lock()
		for s.ahead > forwardWindow && !s.closed {
			s.changed.Wait()
		}
		closed := s.closed
		s.mu.Unlock()
		if closed {
			return
		}
		n, err := s.conn.Read(buffer)
		if n > 0 {
			s.mu.Lock()
			s.ahead += n
			s.mu.Unlock()
			s.tab.frame('O', buffer[:n])
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				// The other end has no more to send; it may still take what the app has.
				s.tab.send(message{Ev: "eof"})
			} else {
				s.lost(err)
			}
			return
		}
	}
}

// write hands the connection what the app sends, in order, and tells the app how much
// the connection has taken.
func (s *stream) write() {
	for {
		s.mu.Lock()
		for len(s.waiting) == 0 && !s.closed {
			s.changed.Wait()
		}
		if s.closed {
			s.mu.Unlock()
			return
		}
		piece := s.waiting[0]
		s.waiting = s.waiting[1:]
		s.mu.Unlock()
		if piece == nil {
			// The app has no more to send: the other end is told, and may still answer.
			if tcp, ok := s.conn.(*net.TCPConn); ok {
				tcp.CloseWrite()
			}
			return
		}
		if _, err := s.conn.Write(piece); err != nil {
			s.lost(err)
			return
		}
		size := int64(len(piece))
		s.tab.send(message{Ev: "took", Size: &size})
	}
}

// put takes what the app sends for the connection; nil is the end of it.
func (s *stream) put(piece []byte) {
	s.mu.Lock()
	if !s.closed {
		s.waiting = append(s.waiting, piece)
	}
	s.mu.Unlock()
	s.changed.Broadcast()
}

// took hears how much of what was sent to the app has been passed on there.
func (s *stream) took(size int) {
	s.mu.Lock()
	s.ahead -= size
	s.mu.Unlock()
	s.changed.Broadcast()
}

// lost ends a connection that broke, and says so. (One that was closed from here says
// nothing: whoever closed it knows.)
func (s *stream) lost(err error) {
	s.mu.Lock()
	closed := s.closed
	s.mu.Unlock()
	if closed {
		return
	}
	s.close()
	s.tab.send(message{Ev: "closed", Note: &note{Kind: "error", Text: reason(err), Error: true}})
}

// close ends the connection, and with it whoever reads or writes it.
func (s *stream) close() {
	s.mu.Lock()
	s.closed, s.waiting = true, nil
	s.mu.Unlock()
	s.changed.Broadcast()
	s.conn.Close()
}
