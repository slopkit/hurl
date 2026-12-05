// example-data: one request touches Postgres (DATABASE_URL) and the S3 bucket
// (S3_*) that Push provisions, and reports both.
package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/minio/minio-go/v7"
	"github.com/minio/minio-go/v7/pkg/credentials"
)

func checkPostgres(ctx context.Context) (string, error) {
	conn, err := pgx.Connect(ctx, os.Getenv("DATABASE_URL"))
	if err != nil {
		return "", err
	}
	defer conn.Close(ctx)
	if _, err := conn.Exec(ctx, `CREATE TABLE IF NOT EXISTS visits (at timestamptz NOT NULL DEFAULT now())`); err != nil {
		return "", err
	}
	var n int
	err = conn.QueryRow(ctx, `WITH v AS (INSERT INTO visits DEFAULT VALUES) SELECT count(*) + 1 FROM visits`).Scan(&n)
	return fmt.Sprintf("visits=%d", n), err
}

func checkS3(ctx context.Context) (string, error) {
	u, err := url.Parse(os.Getenv("S3_ENDPOINT"))
	if err != nil {
		return "", err
	}
	client, err := minio.New(u.Host, &minio.Options{
		Creds:        credentials.NewStaticV4(os.Getenv("S3_ACCESS_KEY_ID"), os.Getenv("S3_SECRET_ACCESS_KEY"), ""),
		Secure:       u.Scheme == "https",
		Region:       os.Getenv("S3_REGION"),
		BucketLookup: minio.BucketLookupPath,
	})
	if err != nil {
		return "", err
	}
	bucket, body := os.Getenv("S3_BUCKET"), []byte(time.Now().UTC().Format(time.RFC3339))
	if _, err := client.PutObject(ctx, bucket, "hello.txt", bytes.NewReader(body), int64(len(body)), minio.PutObjectOptions{}); err != nil {
		return "", err
	}
	obj, err := client.GetObject(ctx, bucket, "hello.txt", minio.GetObjectOptions{})
	if err != nil {
		return "", err
	}
	defer obj.Close()
	got, err := io.ReadAll(obj)
	if err != nil {
		return "", err
	}
	if !bytes.Equal(got, body) {
		return "", fmt.Errorf("read back %q, wrote %q", got, body)
	}
	return "bucket=" + bucket, nil
}

func main() {
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
		defer cancel()
		status := http.StatusOK
		line := "Hello from example-data"
		for _, c := range []struct {
			name  string
			check func(context.Context) (string, error)
		}{{"postgres", checkPostgres}, {"s3", checkS3}} {
			detail, err := c.check(ctx)
			if err != nil {
				status = http.StatusInternalServerError
				line += fmt.Sprintf(" | %s: error: %v", c.name, err)
			} else {
				line += fmt.Sprintf(" | %s: ok (%s)", c.name, detail)
			}
		}
		w.WriteHeader(status)
		fmt.Fprintln(w, line)
	})
	fmt.Println("Starting server on :80")
	if err := http.ListenAndServe(":80", nil); err != nil {
		panic(err)
	}
}
