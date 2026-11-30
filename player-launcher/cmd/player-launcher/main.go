package main

import (
	"context"
	"os"
	"os/signal"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/app"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	code := app.MainContext(ctx, os.Args[1:], os.Stdout, os.Stderr)
	// os.Exit skips deferred calls, so release the signal handler explicitly.
	stop()
	os.Exit(code)
}
