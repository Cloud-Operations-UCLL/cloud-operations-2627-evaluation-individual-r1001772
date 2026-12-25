package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

const (
	maxLeakBytes = 64 << 20
	maxLeakRate  = 1 << 20
)

var buildVersion = "dev"

type config struct {
	version            string
	errorRatePercent   int
	leakBytesPerSecond int
}

type application struct {
	config             config
	requestSequence    atomic.Uint64
	successfulRequests atomic.Uint64
	failedRequests     atomic.Uint64
	retainedBytes      atomic.Int64
	leakMu             sync.Mutex
	leakChunks         [][]byte
}

func loadConfig(getenv func(string) string) (config, error) {
	cfg := config{version: getenv("APP_VERSION")}
	if cfg.version == "" {
		cfg.version = buildVersion
	}

	errorRate, err := readBoundedInt(getenv, "ERROR_RATE_PERCENT", 0, 100)
	if err != nil {
		return config{}, err
	}
	cfg.errorRatePercent = errorRate

	leakRate, err := readBoundedInt(getenv, "LEAK_BYTES_PER_SECOND", 0, maxLeakRate)
	if err != nil {
		return config{}, err
	}
	cfg.leakBytesPerSecond = leakRate
	return cfg, nil
}

func readBoundedInt(getenv func(string) string, name string, minValue, maxValue int) (int, error) {
	value := getenv(name)
	if value == "" {
		return 0, nil
	}

	parsed, err := strconv.Atoi(value)
	if err != nil {
		return 0, fmt.Errorf("%s must be an integer: %w", name, err)
	}
	if parsed < minValue || parsed > maxValue {
		return 0, fmt.Errorf("%s must be between %d and %d", name, minValue, maxValue)
	}
	return parsed, nil
}

func newApplication(cfg config) *application {
	return &application{config: cfg}
}

func (a *application) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", healthHandler)
	mux.HandleFunc("/readyz", healthHandler)
	mux.HandleFunc("/metrics", a.metricsHandler)
	mux.HandleFunc("/", a.rootHandler)
	return mux
}

func healthHandler(w http.ResponseWriter, _ *http.Request) {
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte("ok\n"))
}

func (a *application) rootHandler(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	w.Header().Set("X-App-Version", a.config.version)
	requestNumber := a.requestSequence.Add(1)
	if requestFails(requestNumber, a.config.errorRatePercent) {
		a.failedRequests.Add(1)
		http.Error(w, "injected error", http.StatusInternalServerError)
		return
	}

	a.successfulRequests.Add(1)
	if _, err := fmt.Fprintf(w, "cloud operations demo (%s)\n", a.config.version); err != nil {
		log.Printf("write response: %v", err)
	}
}

func requestFails(requestNumber uint64, errorRatePercent int) bool {
	// Distribute failures evenly so short canary samples reflect the configured rate.
	requestPosition := (requestNumber - 1) % 100
	rate := uint64(errorRatePercent)
	return (requestPosition+1)*rate/100 > requestPosition*rate/100
}

func (a *application) metricsHandler(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	_, err := fmt.Fprintf(w, `# HELP demo_http_requests_total HTTP requests by response status.
# TYPE demo_http_requests_total counter
demo_http_requests_total{status_code="200"} %d
demo_http_requests_total{status_code="500"} %d
# HELP demo_retained_memory_bytes Memory retained by the bounded leak experiment.
# TYPE demo_retained_memory_bytes gauge
demo_retained_memory_bytes %d
`, a.successfulRequests.Load(), a.failedRequests.Load(), a.retainedBytes.Load())
	if err != nil {
		log.Printf("write metrics: %v", err)
	}
}

func (a *application) addLeakBytes(size int) {
	if size <= 0 {
		return
	}

	a.leakMu.Lock()
	defer a.leakMu.Unlock()

	remaining := maxLeakBytes - int(a.retainedBytes.Load())
	if remaining <= 0 {
		return
	}
	if size > remaining {
		size = remaining
	}

	chunk := make([]byte, size)
	for i := 0; i < len(chunk); i += 4096 {
		chunk[i] = 1
	}
	a.leakChunks = append(a.leakChunks, chunk)
	a.retainedBytes.Add(int64(size))
}

func (a *application) runLeakExperiment() {
	if a.config.leakBytesPerSecond == 0 {
		return
	}

	ticker := time.NewTicker(time.Second)
	go func() {
		for range ticker.C {
			a.addLeakBytes(a.config.leakBytesPerSecond)
		}
	}()
}

func main() {
	cfg, err := loadConfig(os.Getenv)
	if err != nil {
		log.Fatal(err)
	}

	app := newApplication(cfg)
	app.runLeakExperiment()

	server := &http.Server{
		Addr:              ":8080",
		Handler:           app.handler(),
		ReadHeaderTimeout: 5 * time.Second,
	}
	log.Printf("starting demo version=%s", cfg.version)
	if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}
