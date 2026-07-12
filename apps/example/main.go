package main

import (
	"fmt"
	"net/http"
	"os"
)

func main() {
	port := "80"
	env := os.Getenv("APP_ENV")
	if env == "" {
		env = "development"
	}

	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "<h1>Hello from %s!</h1><p>Environment: %s</p>", "example", env)
	})

	fmt.Printf("Starting server on :%s (env: %s)\n", port, env)
	http.ListenAndServe(":"+port, nil)
}
