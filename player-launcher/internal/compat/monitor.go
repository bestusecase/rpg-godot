package compat

import (
	"bytes"
	"io"
	"sync"
)

// maxScanLine bounds the per-stream scanner buffer. A rejection line carries
// only version metadata; anything larger is forwarded but no longer scanned.
const maxScanLine = 16 << 10

// Monitor forwards a child's stdout and stderr unchanged and captures the first
// structured compatibility rejection. It never logs or retains unparsed output.
type Monitor struct {
	mu       sync.Mutex
	mismatch Mismatch
	found    bool

	stdout *scanWriter
	stderr *scanWriter
}

// NewMonitor wraps the launcher's output streams. A nil writer falls back to
// io.Discard so tests can tap only one stream.
func NewMonitor(stdout, stderr io.Writer) *Monitor {
	monitor := &Monitor{}
	monitor.stdout = &scanWriter{monitor: monitor, out: writerOrDiscard(stdout)}
	monitor.stderr = &scanWriter{monitor: monitor, out: writerOrDiscard(stderr)}
	return monitor
}

// Stdout returns the forwarding writer for the child's standard output.
func (m *Monitor) Stdout() io.Writer { return m.stdout }

// Stderr returns the forwarding writer for the child's standard error.
func (m *Monitor) Stderr() io.Writer { return m.stderr }

// Rejection returns the first structured rejection, if any. The returned value
// contains only the whitelisted version matrix.
func (m *Monitor) Rejection() (Mismatch, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.mismatch, m.found
}

// Flush scans a final line that did not end in a newline.
func (m *Monitor) Flush() {
	m.stdout.flush()
	m.stderr.flush()
}

func (m *Monitor) consider(line string) {
	mismatch, ok := ParseRejectionLine(line)
	if !ok {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.found {
		return
	}
	m.mismatch = mismatch
	m.found = true
}

func writerOrDiscard(writer io.Writer) io.Writer {
	if writer == nil {
		return io.Discard
	}
	return writer
}

type scanWriter struct {
	monitor *Monitor
	out     io.Writer

	mu      sync.Mutex
	partial []byte
}

func (w *scanWriter) Write(p []byte) (int, error) {
	written, err := w.out.Write(p)
	w.scan(p)
	return written, err
}

func (w *scanWriter) scan(p []byte) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.partial = append(w.partial, p...)
	for {
		index := bytes.IndexByte(w.partial, '\n')
		if index < 0 {
			break
		}
		line := string(w.partial[:index])
		w.partial = w.partial[index+1:]
		w.monitor.consider(line)
	}
	if len(w.partial) > maxScanLine {
		w.partial = append([]byte(nil), w.partial[len(w.partial)-maxScanLine:]...)
	}
}

func (w *scanWriter) flush() {
	w.mu.Lock()
	if len(w.partial) == 0 {
		w.mu.Unlock()
		return
	}
	line := string(w.partial)
	w.partial = nil
	w.mu.Unlock()
	w.monitor.consider(line)
}
