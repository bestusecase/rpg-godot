package main

import (
	"context"
	"os"
	"os/signal"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/app"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	os.Exit(app.MainContext(ctx, os.Args[1:], os.Stdout, os.Stderr))
}
