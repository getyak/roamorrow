package harness

import (
	"embed"
	"github.com/gin-gonic/gin"
)

//go:embed companionweb/*
var companionWeb embed.FS

func registerCompanionWeb(r *gin.Engine) {
	for path, kind := range map[string]string{"index.html": "text/html", "app.css": "text/css", "app.js": "text/javascript"} {
		route := "/companion/" + path
		if path == "index.html" {
			route = "/companion"
		}
		data, err := companionWeb.ReadFile("companionweb/" + path)
		if err != nil {
			panic(err)
		}
		r.GET(route, func(c *gin.Context) {
			c.Header("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; form-action 'none'; base-uri 'none'; frame-ancestors 'none'")
			c.Header("Referrer-Policy", "no-referrer")
			c.Header("X-Content-Type-Options", "nosniff")
			c.Header("Cache-Control", "no-store")
			c.Data(200, kind+"; charset=utf-8", data)
		})
	}
}
