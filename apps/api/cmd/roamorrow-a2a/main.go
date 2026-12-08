package main

import (
	"context"
	"errors"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/getyak/solo-compass/api/internal/harness"
	"github.com/gin-gonic/gin"
)

func main() {
	cfg, err := harness.LoadConfig()
	if err != nil || cfg.DeepSeekAPIKey == "" {
		log.Fatal("Roamorrow A2A requires valid account and model configuration")
	}
	var store harness.Store
	if cfg.FirstPartyAuth {
		db, err := harness.OpenHarnessDB(cfg.DatabaseDSN)
		if err != nil {
			log.Fatal("Roamorrow A2A account database unavailable")
		}
		defer db.Close()
		store = harness.NewPostgresStore(db)
	} else if cfg.SupabaseURL == "" || cfg.SupabaseAnonKey == "" {
		log.Fatal("Roamorrow A2A account configuration missing")
	}
	owner := strings.TrimSpace(os.Getenv("ROAMORROW_A2A_OWNER_ID"))
	if owner == "" {
		log.Fatal("ROAMORROW_A2A_OWNER_ID is required")
	}
	port := os.Getenv("PORT")
	if port == "" {
		port = "18856"
	}
	listener, err := net.Listen("tcp4", net.JoinHostPort("127.0.0.1", port))
	if err != nil {
		log.Fatal("Roamorrow A2A could not listen on the configured loopback port")
	}
	host := listener.Addr().String()
	lifetime, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	gin.SetMode(gin.ReleaseMode)
	router := gin.New()
	router.Use(harness.NewRecovery(os.Stderr))
	router.RedirectTrailingSlash = false
	harness.NewServer(cfg, store, nil).RegisterPersonalA2A(router, lifetime, "http://"+host, owner)
	server := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Host != host {
				http.Error(w, "Use the configured loopback origin", http.StatusBadRequest)
				return
			}
			router.ServeHTTP(w, r)
		}),
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second,
		WriteTimeout: 125 * time.Second, IdleTimeout: 30 * time.Second,
		MaxHeaderBytes: 16 * 1024,
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		<-lifetime.Done()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = server.Shutdown(ctx)
	}()
	log.Printf("Roamorrow A2A ready at http://%s", host)
	if err := server.Serve(listener); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal("Roamorrow A2A listener stopped unexpectedly")
	}
	stop()
	<-done
}
