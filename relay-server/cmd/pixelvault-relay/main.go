package main

import (
	"context"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"pixelvault-relay/internal/relay"
)

func main() {
	port := envString("PORT", "8080")
	authSecret := os.Getenv("RELAY_AUTH_SECRET")
	licensesFile := envString("LICENSES_FILE", "/data/licenses.json")
	stripeWebhookSecret := os.Getenv("STRIPE_WEBHOOK_SECRET")
	stripePortalURL := os.Getenv("STRIPE_PORTAL_URL")
	maxBodyMB := envInt("MAX_BODY_MB", 36)
	maxTunnels := envInt("MAX_TUNNELS", 2000)
	maxStreams := envInt("MAX_STREAMS_PER_PIXEL", 16)

	if authSecret == "" {
		log.Println("[relay] WARNING: RELAY_AUTH_SECRET is empty (dev mode — accepting any valid pixelId)")
	}

	relayServer := relay.NewServer(relay.Config{
		AuthSecret:          authSecret,
		LicensesFile:        licensesFile,
		StripeWebhookSecret: stripeWebhookSecret,
		StripePortalURL:     stripePortalURL,
		MaxBodyBytes:        int64(maxBodyMB) * 1024 * 1024,
		MaxTunnels:          maxTunnels,
		MaxStreamsPerPixel:  maxStreams,
		StreamTimeout:       10 * time.Minute,
	})

	httpServer := &http.Server{
		Addr:              ":" + port,
		Handler:           relayServer,
		ReadHeaderTimeout: 15 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	go func() {
		log.Printf("[relay] PixelVault E2EE Relay listening on :%s (maxBody=%dMB maxTunnels=%d maxStreams=%d)",
			port, maxBodyMB, maxTunnels, maxStreams)
		if err := httpServer.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("[relay] fatal listen error: %v", err)
		}
	}()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh

	log.Println("[relay] shutting down gracefully...")
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = httpServer.Shutdown(ctx)
	relayServer.Shutdown()
	log.Println("[relay] stopped.")
}

func envString(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func envInt(key string, fallback int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			return n
		}
	}
	return fallback
}
