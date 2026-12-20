package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
	_ "time/tzdata" // Daily schedules need IANA rules in the lean runtime image.

	"github.com/getyak/solo-compass/api/internal/harness"
	"github.com/getyak/solo-compass/api/internal/reviews"
	"github.com/getyak/solo-compass/api/migrate"
	"github.com/gin-gonic/gin"
)

var buildRevision = "unknown"

func main() {
	if len(os.Args) == 2 && os.Args[1] == "private-pair" {
		cfg, e := harness.LoadConfig()
		if e != nil || !cfg.FirstPartyAuth || !cfg.PrivateServer {
			log.Fatal("private mode required")
		}
		var input struct{ Password, Ticket string }
		if json.NewDecoder(io.LimitReader(os.Stdin, 4096)).Decode(&input) != nil {
			log.Fatal("invalid pairing input")
		}
		db, e := harness.OpenHarnessDB(cfg.DatabaseDSN)
		if e != nil {
			log.Fatal("private store not ready")
		}
		defer db.Close()
		if harness.ProvisionPrivateOwner(context.Background(), db, input.Password, input.Ticket) != nil {
			log.Fatal("private pairing failed")
		}
		return
	}
	db, err := reviews.OpenDB(os.Getenv("DATABASE_URL"))
	if err != nil {
		log.Printf("warn: database unavailable (%v) — /v1 endpoints will return 503", err)
	}

	cfg, err := harness.LoadConfig()
	if err != nil {
		log.Fatalf("harness config: %v", err)
	}

	if !cfg.FirstPartyAuth || cfg.DatabaseDSN == "" {
		log.Fatal("first-party accounts require a reachable Harness database")
	}

	// Harness private database: separate from DATABASE_URL so this service
	// never reuses another application's database. Migrations live in the
	// runtime image (apps/api/migrations/harness) and are idempotent.
	if len(os.Args) > 1 && os.Args[1] == "migrate" {
		hdb, err := harness.OpenHarnessDB(cfg.DatabaseDSN)
		if err != nil {
			log.Fatalf("harness database: %v", err)
		}
		if err := migrate.Run(hdb, cfg.MigrationsDir); err != nil {
			log.Fatalf("harness migrations failed: %v", err)
		}
		log.Printf("harness migrations applied")
		return
	}

	var store harness.Store
	var privateDB *sql.DB
	if cfg.DatabaseDSN != "" {
		hdb, err := harness.OpenHarnessDB(cfg.DatabaseDSN)
		if err != nil {
			// The supervisor retries startup if PostgreSQL is still coming up.
			// Staying alive here would leave the API permanently without its store.
			log.Fatal("configured harness database is not reachable")
		}
		if err := migrate.Run(hdb, cfg.MigrationsDir); err != nil {
			log.Fatalf("harness migrations failed: %v", err)
		}
		store = harness.NewPostgresStore(hdb)
		privateDB = hdb
	}

	srv := harness.NewServer(cfg, store, privateDB)

	r := gin.New()
	// Query-free access log + request-dump-free recovery: OAuth callback codes
	// and states must never reach logs (gin.Default() would leak them).
	r.Use(harness.NewLogger(os.Stdout), harness.NewRecovery(os.Stdout))

	// Health check — always available, no DB dependency.
	r.GET("/healthz", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{"status": "ok", "revision": buildRevision})
	})
	var ping func(context.Context) error
	if privateDB != nil {
		ping = privateDB.PingContext
	}
	r.GET("/readyz", readiness(ping))
	r.GET("/v1/ios/testflight-update", testFlightUpdate(os.Getenv("TESTFLIGHT_UPDATE_FEED"), time.Now))

	// v1 API — requires database.
	v1 := r.Group("/v1")
	{
		v1.GET("/experiences/:id/solo-score", func(c *gin.Context) {
			if db == nil {
				c.JSON(http.StatusServiceUnavailable, gin.H{"error": "database unavailable"})
				return
			}
			reviews.HandleGetSoloScore(c, db)
		})
	}

	// DeepSeek onboarding harness (frozen wire contract):
	// /v1/harness/* + /mcp.
	srv.Register(r)

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	bindHost := os.Getenv("ROAMORROW_BIND_HOST")
	if bindHost != "" && bindHost != "127.0.0.1" && bindHost != "::1" {
		log.Fatal("Roamorrow bind host must be loopback when explicitly configured")
	}
	httpSrv := &http.Server{
		Addr:              net.JoinHostPort(bindHost, port),
		Handler:           r,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       60 * time.Second,
		WriteTimeout:      180 * time.Second,
		IdleTimeout:       60 * time.Second,
	}
	lifetime, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go srv.RunDailyBrief(lifetime)
	chatWorkerDone := make(chan struct{})
	go func() {
		defer close(chatWorkerDone)
		srv.RunAgentChats(lifetime)
	}()
	go srv.RunCompanionEvents(lifetime)
	go srv.RunCompanionChecks(lifetime)
	companionWorkerDone := make(chan struct{})
	go func() {
		defer close(companionWorkerDone)
		srv.RunCompanionChats(lifetime)
	}()
	drained := make(chan struct{})
	go func() {
		<-lifetime.Done()
		drain, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(drain)
		close(drained)
	}()
	log.Printf("listening on :%s", port)
	if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatalf("server failed: %v", err)
	}
	stop()
	<-drained
	<-chatWorkerDone
	<-companionWorkerDone
}
