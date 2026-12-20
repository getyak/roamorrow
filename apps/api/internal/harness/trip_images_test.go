package harness

import "testing"

func TestTripImageURLs(t *testing.T) {
	ok := webImage{URL: "https://cf.bstatic.com/thumb.jpg", Description: "Sample"}
	got := tripImages([]webImage{ok, ok, {URL: "http://cf.bstatic.com/x"}, {URL: "https://cf.bstatic.com.fake.test/x"}, {URL: "https://user@cf.bstatic.com/y"}, {URL: "https://127.0.0.1/"}})
	if len(got) != 1 || got[0] != ok {
		t.Fatal("unsafe or duplicate trip image")
	}
}
