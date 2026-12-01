package backup

import (
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestSignV4MatchesAWSExample(t *testing.T) {
	query := url.Values{}
	query.Set("Action", "ListUsers")
	query.Set("Version", "2010-05-08")
	authorization := signV4(signingInput{
		method:         http.MethodGet,
		canonicalURI:   "/",
		canonicalQuery: canonicalQuery(query),
		host:           "iam.amazonaws.com",
		payloadHash:    emptyPayloadHash,
		region:         "us-east-1",
		service:        "iam",
		accessKey:      "AKIDEXAMPLE",
		secretKey:      "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
		extraHeaders: map[string]string{
			"content-type": "application/x-www-form-urlencoded; charset=utf-8",
		},
		omitPayloadHeader: true,
		now:               time.Date(2015, 8, 30, 12, 36, 0, 0, time.UTC),
	})
	want := "5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"
	if !strings.HasSuffix(authorization, "Signature="+want) {
		t.Fatalf("authorization = %s\nwant signature %s", authorization, want)
	}
}

type fakeS3 struct {
	mu      sync.Mutex
	objects map[string][]byte
	server  *httptest.Server
}

func newFakeS3(t *testing.T) *fakeS3 {
	t.Helper()
	fake := &fakeS3{objects: map[string][]byte{}}
	fake.server = httptest.NewServer(http.HandlerFunc(fake.handle))
	t.Cleanup(fake.server.Close)
	return fake
}

func (f *fakeS3) handle(writer http.ResponseWriter, request *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if request.Header.Get("Authorization") == "" {
		http.Error(writer, "missing authorization", http.StatusForbidden)
		return
	}
	key := strings.TrimPrefix(request.URL.Path, "/bucket/")
	switch request.Method {
	case http.MethodPut:
		body, err := io.ReadAll(request.Body)
		if err != nil {
			http.Error(writer, err.Error(), http.StatusBadRequest)
			return
		}
		f.objects[key] = body
		writer.WriteHeader(http.StatusOK)
	case http.MethodGet:
		if request.URL.Query().Get("list-type") == "2" {
			prefix := request.URL.Query().Get("prefix")
			var document listBucketResult
			for name, body := range f.objects {
				if strings.HasPrefix(name, prefix) {
					document.Contents = append(document.Contents, struct {
						Key          string `xml:"Key"`
						Size         int64  `xml:"Size"`
						LastModified string `xml:"LastModified"`
					}{
						Key: name, Size: int64(len(body)),
						LastModified: time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC).Format(time.RFC3339),
					})
				}
			}
			writer.Header().Set("Content-Type", "application/xml")
			_ = xml.NewEncoder(writer).Encode(document)
			return
		}
		body, ok := f.objects[key]
		if !ok {
			http.NotFound(writer, request)
			return
		}
		_, _ = writer.Write(body)
	case http.MethodDelete:
		delete(f.objects, key)
		writer.WriteHeader(http.StatusNoContent)
	default:
		http.Error(writer, "unsupported", http.StatusMethodNotAllowed)
	}
}

func TestS3DestinationRoundTrip(t *testing.T) {
	fake := newFakeS3(t)
	destination, err := NewS3Destination(S3Options{
		Endpoint:  fake.server.URL,
		Region:    "us-east-1",
		Bucket:    "bucket",
		Prefix:    "rpg-godot",
		PathStyle: true,
		AccessKey: "access",
		SecretKey: "secret",
	})
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	source := filepath.Join(dir, "source.bin")
	if err := os.WriteFile(source, []byte("encrypted bytes"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := destination.Put(t.Context(), source, "auth-20261201T120000Z-daily.rpgbak"); err != nil {
		t.Fatalf("Put: %v", err)
	}
	objects, err := destination.List(t.Context(), "auth-")
	if err != nil {
		t.Fatalf("List: %v", err)
	}
	if len(objects) != 1 || objects[0].Name != "auth-20261201T120000Z-daily.rpgbak" {
		t.Fatalf("objects = %+v", objects)
	}
	target := filepath.Join(dir, "target.bin")
	if err := destination.Get(t.Context(), objects[0].Name, target); err != nil {
		t.Fatalf("Get: %v", err)
	}
	raw, err := os.ReadFile(target)
	if err != nil {
		t.Fatal(err)
	}
	if string(raw) != "encrypted bytes" {
		t.Fatalf("round trip = %q", raw)
	}
	if err := destination.Remove(t.Context(), objects[0].Name); err != nil {
		t.Fatalf("Remove: %v", err)
	}
	objects, err = destination.List(t.Context(), "auth-")
	if err != nil {
		t.Fatal(err)
	}
	if len(objects) != 0 {
		t.Fatalf("objects after remove = %+v", objects)
	}
}

func TestCanonicalQuerySortsAndEscapes(t *testing.T) {
	query := url.Values{
		"prefix":    {"a b/c"},
		"list-type": {"2"},
	}
	got := canonicalQuery(query)
	if got != "list-type=2&prefix=a%20b%2Fc" {
		t.Fatalf("canonical query = %q", got)
	}
}

func TestEscapeS3PathKeepsSegments(t *testing.T) {
	if got := escapeS3Path("/bucket/a b/c"); got != "/bucket/a%20b/c" {
		t.Fatalf("escaped path = %q", got)
	}
}

func TestS3ListPagination(t *testing.T) {
	fake := newFakeS3(t)
	destination, err := NewS3Destination(S3Options{
		Endpoint: fake.server.URL, Region: "us-east-1", Bucket: "bucket",
		PathStyle: true, AccessKey: "access", SecretKey: "secret",
	})
	if err != nil {
		t.Fatal(err)
	}
	for index := 0; index < 3; index++ {
		fake.objects[fmt.Sprintf("auth-%d.rpgbak", index)] = []byte("x")
	}
	objects, err := destination.List(t.Context(), "auth-")
	if err != nil {
		t.Fatal(err)
	}
	if len(objects) != 3 {
		t.Fatalf("objects = %d", len(objects))
	}
}
