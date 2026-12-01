// Command ops is the operator status and service-control CLI.
//
// It reads the auth health endpoint, the game server's loopback-only admin
// socket, a read-only view of the auth database, and the data-deploy state
// document. Start/stop/restart are local process operations backed by PID
// files; content rollback delegates to the data-deploy worker. No privileged
// operation is exposed through the game WebSocket protocol.
package main

import (
	"context"
	"os"
	"os/signal"
	"syscall"

	"github.com/bestusecase/rpg-godot/services/ops/internal/cli"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	os.Exit(cli.Run(ctx, os.Args[1:], os.Stdout, os.Stderr))
}
