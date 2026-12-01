package backup

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const (
	emptyPayloadHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	s3Service        = "s3"
)

// S3Options configures an S3-compatible destination. Credentials are read from
// the process environment (standard AWS variables) unless supplied directly by
// a caller; they are never read from the ops JSON file and never logged.
type S3Options struct {
	Endpoint     string
	Region       string
	Bucket       string
	Prefix       string
	PathStyle    bool
	AccessKey    string
	SecretKey    string
	SessionToken string
}

// S3Destination stores backups in an S3-compatible bucket using standard AWS
// Signature Version 4. It deliberately uses only the standard library so the
// ops binary stays small and dependency-free.
type S3Destination struct {
	endpoint     *url.URL
	region       string
	bucket       string
	prefix       string
	pathStyle    bool
	accessKey    string
	secretKey    string
	sessionToken string
	client       *http.Client
	now          func() time.Time
}

// NewS3Destination validates an S3 destination and resolves credentials.
func NewS3Destination(options S3Options) (*S3Destination, error) {
	endpoint := strings.TrimSpace(options.Endpoint)
	if endpoint == "" {
		return nil, errors.New("backup s3 endpoint is not configured")
	}
	parsed, err := url.Parse(endpoint)
	if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
		return nil, fmt.Errorf("backup s3 endpoint must be an http(s) URL")
	}
	region := firstNonEmpty(options.Region, os.Getenv("AWS_REGION"), os.Getenv("AWS_DEFAULT_REGION"))
	if region == "" {
		return nil, errors.New("backup s3 region is not configured")
	}
	bucket := strings.TrimSpace(options.Bucket)
	if bucket == "" {
		return nil, errors.New("backup s3 bucket is not configured")
	}
	accessKey := firstNonEmpty(options.AccessKey, os.Getenv("AWS_ACCESS_KEY_ID"))
	secretKey := firstNonEmpty(options.SecretKey, os.Getenv("AWS_SECRET_ACCESS_KEY"))
	sessionToken := firstNonEmpty(options.SessionToken, os.Getenv("AWS_SESSION_TOKEN"))
	if accessKey == "" || secretKey == "" {
		return nil, errors.New("backup s3 credentials are not configured (AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY)")
	}
	return &S3Destination{
		endpoint:     parsed,
		region:       region,
		bucket:       bucket,
		prefix:       strings.Trim(strings.TrimSpace(options.Prefix), "/"),
		pathStyle:    options.PathStyle,
		accessKey:    accessKey,
		secretKey:    secretKey,
		sessionToken: sessionToken,
		client:       &http.Client{Timeout: 5 * time.Minute},
		now:          time.Now,
	}, nil
}

func (s *S3Destination) Name() string {
	return fmt.Sprintf("s3:%s/%s/%s", s.endpoint.Host, s.bucket, s.prefix)
}

func (s *S3Destination) objectKey(name string) string {
	if s.prefix == "" {
		return name
	}
	return s.prefix + "/" + name
}

func (s *S3Destination) Put(ctx context.Context, localPath, name string) error {
	if err := validateObjectName(name); err != nil {
		return err
	}
	file, err := os.Open(localPath)
	if err != nil {
		return fmt.Errorf("open local backup: %w", err)
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return fmt.Errorf("stat local backup: %w", err)
	}
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		return fmt.Errorf("hash local backup: %w", err)
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return fmt.Errorf("rewind local backup: %w", err)
	}
	payloadHash := hex.EncodeToString(hash.Sum(nil))
	response, err := s.do(ctx, http.MethodPut, s.objectKey(name), nil, file, info.Size(), payloadHash)
	if err != nil {
		return fmt.Errorf("upload backup %s: %w", name, err)
	}
	defer response.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 4096))
	if response.StatusCode < 200 || response.StatusCode > 299 {
		return fmt.Errorf("upload backup %s: s3 returned %s", name, response.Status)
	}
	return nil
}

func (s *S3Destination) Get(ctx context.Context, name, localPath string) error {
	if err := validateObjectName(name); err != nil {
		return err
	}
	response, err := s.do(ctx, http.MethodGet, s.objectKey(name), nil, nil, 0, emptyPayloadHash)
	if err != nil {
		return fmt.Errorf("download backup %s: %w", name, err)
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode > 299 {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 4096))
		return fmt.Errorf("download backup %s: s3 returned %s", name, response.Status)
	}
	return writeReaderAtomic(response.Body, localPath, 0o600)
}

func (s *S3Destination) List(ctx context.Context, prefix string) ([]Object, error) {
	query := url.Values{}
	query.Set("list-type", "2")
	query.Set("prefix", s.objectKey(prefix))
	objects := []Object{}
	for {
		response, err := s.do(ctx, http.MethodGet, "", query, nil, 0, emptyPayloadHash)
		if err != nil {
			return nil, fmt.Errorf("list backups: %w", err)
		}
		if response.StatusCode < 200 || response.StatusCode > 299 {
			_ = response.Body.Close()
			return nil, fmt.Errorf("list backups: s3 returned %s", response.Status)
		}
		var document listBucketResult
		err = xml.NewDecoder(response.Body).Decode(&document)
		_ = response.Body.Close()
		if err != nil {
			return nil, fmt.Errorf("decode s3 list response: %w", err)
		}
		for _, entry := range document.Contents {
			name := entry.Key
			if s.prefix != "" {
				name = strings.TrimPrefix(name, s.prefix+"/")
			}
			modified := time.Time{}
			if entry.LastModified != "" {
				modified, _ = time.Parse(time.RFC3339, entry.LastModified)
			}
			objects = append(objects, Object{
				Name:         name,
				Size:         entry.Size,
				LastModified: modified.UTC(),
			})
		}
		if !document.IsTruncated || document.NextContinuationToken == "" {
			break
		}
		query.Set("continuation-token", document.NextContinuationToken)
	}
	return objects, nil
}

func (s *S3Destination) Remove(ctx context.Context, name string) error {
	if err := validateObjectName(name); err != nil {
		return err
	}
	response, err := s.do(ctx, http.MethodDelete, s.objectKey(name), nil, nil, 0, emptyPayloadHash)
	if err != nil {
		return fmt.Errorf("remove backup %s: %w", name, err)
	}
	defer response.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 4096))
	if response.StatusCode < 200 || response.StatusCode > 299 {
		return fmt.Errorf("remove backup %s: s3 returned %s", name, response.Status)
	}
	return nil
}

func (s *S3Destination) do(
	ctx context.Context,
	method, key string,
	query url.Values,
	body io.ReadSeeker,
	contentLength int64,
	payloadHash string,
) (*http.Response, error) {
	host := s.endpoint.Host
	requestPath := ""
	if s.pathStyle {
		requestPath = "/" + s.bucket
		if key != "" {
			requestPath += "/" + key
		}
	} else {
		host = s.bucket + "." + s.endpoint.Host
		if key != "" {
			requestPath = "/" + key
		}
	}
	escapedPath := escapeS3Path(requestPath)
	encodedQuery := canonicalQuery(query)
	requestURL := &url.URL{
		Scheme:   s.endpoint.Scheme,
		Host:     host,
		Path:     requestPath,
		RawPath:  escapedPath,
		RawQuery: encodedQuery,
	}
	request, err := http.NewRequestWithContext(ctx, method, requestURL.String(), body)
	if err != nil {
		return nil, err
	}
	if contentLength > 0 {
		request.ContentLength = contentLength
	}

	now := time.Now
	if s.now != nil {
		now = s.now
	}
	nowTime := now().UTC()
	authorization := signV4(signingInput{
		method:         method,
		canonicalURI:   escapedPath,
		canonicalQuery: encodedQuery,
		host:           host,
		payloadHash:    payloadHash,
		region:         s.region,
		service:        s3Service,
		accessKey:      s.accessKey,
		secretKey:      s.secretKey,
		sessionToken:   s.sessionToken,
		now:            nowTime,
	})
	request.Header.Set("x-amz-date", nowTime.Format("20060102T150405Z"))
	request.Header.Set("x-amz-content-sha256", payloadHash)
	if s.sessionToken != "" {
		request.Header.Set("x-amz-security-token", s.sessionToken)
	}
	request.Header.Set("Authorization", authorization)
	return s.client.Do(request)
}

type listBucketResult struct {
	Contents []struct {
		Key          string `xml:"Key"`
		Size         int64  `xml:"Size"`
		LastModified string `xml:"LastModified"`
	} `xml:"Contents"`
	IsTruncated           bool   `xml:"IsTruncated"`
	NextContinuationToken string `xml:"NextContinuationToken"`
}

type signingInput struct {
	method            string
	canonicalURI      string
	canonicalQuery    string
	host              string
	payloadHash       string
	region            string
	service           string
	accessKey         string
	secretKey         string
	sessionToken      string
	extraHeaders      map[string]string
	omitPayloadHeader bool
	now               time.Time
}

func signV4(input signingInput) string {
	amzDate := input.now.UTC().Format("20060102T150405Z")
	date := input.now.UTC().Format("20060102")

	headers := map[string]string{
		"host":       input.host,
		"x-amz-date": amzDate,
	}
	if !input.omitPayloadHeader {
		headers["x-amz-content-sha256"] = input.payloadHash
	}
	for name, value := range input.extraHeaders {
		headers[strings.ToLower(name)] = value
	}
	if input.sessionToken != "" {
		headers["x-amz-security-token"] = input.sessionToken
	}
	signedHeaderNames := make([]string, 0, len(headers))
	for name := range headers {
		signedHeaderNames = append(signedHeaderNames, name)
	}
	sort.Strings(signedHeaderNames)

	var canonicalHeaders strings.Builder
	for _, name := range signedHeaderNames {
		canonicalHeaders.WriteString(name)
		canonicalHeaders.WriteByte(':')
		canonicalHeaders.WriteString(strings.TrimSpace(headers[name]))
		canonicalHeaders.WriteByte('\n')
	}
	signedHeaders := strings.Join(signedHeaderNames, ";")

	canonicalRequest := strings.Join([]string{
		input.method,
		input.canonicalURI,
		input.canonicalQuery,
		canonicalHeaders.String(),
		signedHeaders,
		input.payloadHash,
	}, "\n")
	scope := date + "/" + input.region + "/" + input.service + "/aws4_request"
	stringToSign := strings.Join([]string{
		"AWS4-HMAC-SHA256",
		amzDate,
		scope,
		sha256Hex([]byte(canonicalRequest)),
	}, "\n")

	dateKey := hmacSHA256([]byte("AWS4"+input.secretKey), []byte(date))
	regionKey := hmacSHA256(dateKey, []byte(input.region))
	serviceKey := hmacSHA256(regionKey, []byte(input.service))
	signingKey := hmacSHA256(serviceKey, []byte("aws4_request"))
	signature := hex.EncodeToString(hmacSHA256(signingKey, []byte(stringToSign)))

	return "AWS4-HMAC-SHA256 Credential=" + input.accessKey + "/" + scope +
		", SignedHeaders=" + signedHeaders + ", Signature=" + signature
}

func canonicalQuery(values url.Values) string {
	if len(values) == 0 {
		return ""
	}
	keys := make([]string, 0, len(values))
	for key := range values {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	var builder strings.Builder
	for index, key := range keys {
		valueList := append([]string(nil), values[key]...)
		sort.Strings(valueList)
		for valueIndex, value := range valueList {
			if index > 0 || valueIndex > 0 {
				builder.WriteByte('&')
			}
			builder.WriteString(uriEscape(key))
			builder.WriteByte('=')
			builder.WriteString(uriEscape(value))
		}
	}
	return builder.String()
}

func escapeS3Path(value string) string {
	if value == "" {
		return "/"
	}
	segments := strings.Split(value, "/")
	for index := range segments {
		segments[index] = uriEscape(segments[index])
	}
	escaped := strings.Join(segments, "/")
	if !strings.HasPrefix(escaped, "/") {
		escaped = "/" + escaped
	}
	return escaped
}

func uriEscape(value string) string {
	escaped := url.QueryEscape(value)
	return strings.ReplaceAll(escaped, "+", "%20")
}

func sha256Hex(value []byte) string {
	sum := sha256.Sum256(value)
	return hex.EncodeToString(sum[:])
}

func writeReaderAtomic(reader io.Reader, target string, mode os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(target), 0o750); err != nil {
		return err
	}
	temporary, err := os.CreateTemp(filepath.Dir(target), "."+filepath.Base(target)+".tmp-*")
	if err != nil {
		return err
	}
	temporaryPath := temporary.Name()
	cleanup := func() {
		_ = temporary.Close()
		_ = os.Remove(temporaryPath)
	}
	if _, err := io.Copy(temporary, reader); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Chmod(mode); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Sync(); err != nil {
		cleanup()
		return err
	}
	if err := temporary.Close(); err != nil {
		_ = os.Remove(temporaryPath)
		return err
	}
	if err := os.Rename(temporaryPath, target); err != nil {
		_ = os.Remove(temporaryPath)
		return err
	}
	return nil
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	return ""
}
