package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestLoadConfigRejectsOutOfRangeValues(t *testing.T) {
	for _, testCase := range []struct {
		name string
		env  map[string]string
	}{
		{name: "negative error rate", env: map[string]string{"ERROR_RATE_PERCENT": "-1"}},
		{name: "error rate over 100", env: map[string]string{"ERROR_RATE_PERCENT": "101"}},
		{name: "invalid leak rate", env: map[string]string{"LEAK_BYTES_PER_SECOND": "large"}},
		{name: "leak rate over cap", env: map[string]string{"LEAK_BYTES_PER_SECOND": "1048577"}},
	} {
		t.Run(testCase.name, func(t *testing.T) {
			_, err := loadConfig(func(key string) string { return testCase.env[key] })
			if err == nil {
				t.Fatal("loadConfig() succeeded for invalid configuration")
			}
		})
	}
}

func TestRootHandlerReportsInjectedErrorsAndMetrics(t *testing.T) {
	app := newApplication(config{version: "test", errorRatePercent: 20})
	handler := app.handler()

	for i := 0; i < 10; i++ {
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/", nil))
		wantStatus := http.StatusOK
		if i == 4 || i == 9 {
			wantStatus = http.StatusInternalServerError
		}
		if response.Code != wantStatus {
			t.Fatalf("request %d: got status %d, want %d", i+1, response.Code, wantStatus)
		}
	}

	metrics := httptest.NewRecorder()
	handler.ServeHTTP(metrics, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	body := metrics.Body.String()
	if !strings.Contains(body, `demo_http_requests_total{status_code="200"} 8`) {
		t.Fatalf("metrics missing successful request count: %s", body)
	}
	if !strings.Contains(body, `demo_http_requests_total{status_code="500"} 2`) {
		t.Fatalf("metrics missing failed request count: %s", body)
	}
}

func TestHealthEndpointsDoNotAffectRequestMetrics(t *testing.T) {
	app := newApplication(config{version: "test"})
	handler := app.handler()

	for _, path := range []string{"/healthz", "/readyz"} {
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, httptest.NewRequest(http.MethodGet, path, nil))
		if response.Code != http.StatusOK {
			t.Fatalf("%s: got status %d, want %d", path, response.Code, http.StatusOK)
		}
	}

	metrics := httptest.NewRecorder()
	handler.ServeHTTP(metrics, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	if !strings.Contains(metrics.Body.String(), `demo_http_requests_total{status_code="200"} 0`) {
		t.Fatalf("health checks were counted as application traffic: %s", metrics.Body.String())
	}
}

func TestLeakExperimentIsBounded(t *testing.T) {
	app := newApplication(config{})
	app.addLeakBytes(maxLeakBytes + 1)

	if got := app.retainedBytes.Load(); got != maxLeakBytes {
		t.Fatalf("retained bytes = %d, want cap %d", got, maxLeakBytes)
	}
}
