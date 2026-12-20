package harness

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
)

type travelRoundTrip func(*http.Request) (*http.Response, error)

func (f travelRoundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
func TestSocialResearchPublicEvidence(t *testing.T) {
	s := NewServer(Config{TikHubAPIKey: "test-synthetic"}, nil, nil)
	s.socialClient.Transport = travelRoundTrip(func(r *http.Request) (*http.Response, error) {
		if r.Header.Get("Authorization") != "Bearer test-synthetic" || r.URL.Host != "api.tikhub.io" || strings.Contains(r.URL.String(), "secret") || !strings.HasPrefix(r.URL.Query().Get("keyword"), "Kyoto ") {
			t.Error("incorrect destination or credentials")
		}
		raw := `{"code":200,"data":{"data":{"items":[{"note":{"id":"abc","title":"<em>Kyoto</em> transit","desc":"Rail tips","user":{"name":"secret"}}},{"note":{"id":"abc","title":"duplicate"}}]}}}`
		if strings.Contains(r.URL.Path, "twitter") {
			raw = `{"code":200,"data":{"timeline":[{"tweet_id":1900000000000000001,"text":"Keep left"},{"tweet_id":"../bad","text":"bad"}]}}`
		}
		if strings.Contains(r.URL.Path, "bilibili") {
			raw = `{"code":200,"data":{"data":{"items":[{"goto":"av","param":"42","av":{"title":"Temple walk","ptime":"1700000000"}}]}}}`
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(raw))}, nil
	})
	e := &toolEnv{s: s, companion: &companionTurnContext{}, currentRequest: "Kyoto itinerary"}
	result, err := toolTravelPosts.run(context.Background(), e, json.RawMessage(`{"destination":"Kyoto"}`))
	b, _ := json.Marshal(result)
	if err != nil || len(result.Provenance) != 3 || strings.Contains(string(b), "secret") || !strings.Contains(string(b), "1900000000000000001") || strings.Contains(string(b), "duplicate") {
		t.Fatalf("bad social projection: %s", b)
	}
	for _, bad := range []string{`{"destination":"private" }`, `{"destination":"Kyoto","platforms":["x","x"]}`, `{"destination":"Kyoto","query":"secret"}`, `{"destination":"Kyoto","platforms":["any"]}`} {
		if _, err := toolTravelPosts.run(context.Background(), e, json.RawMessage(bad)); err == nil {
			t.Fatalf("accepted %s", bad)
		}
	}
}
func TestLiveTravelGuideDSH(t *testing.T) {
	peer := os.Getenv("ROAMORROW_DSH_LIVE_PEER")
	if peer == "" || os.Getenv("TIKHUB_API_KEY") == "" {
		t.Skip("direct opt-in with local worker and public test query only")
	}
	s := NewServer(Config{CompanionRuntime: os.Getenv("ROAMORROW_DSH_LIVE_RUNTIME"), DailyBriefWorkerURL: "http://127.0.0.1:19488", DailyBriefWorkerToken: peer, TikHubAPIKey: os.Getenv("TIKHUB_API_KEY")}, nil, nil)
	s.cfg.TavilyAPIKey = os.Getenv("ROAMORROW_LIVE_TAVILY")
	key := prepareTravelAccount(t, s)
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Minute)
	defer cancel()
	state := companionCheckpoint{Context: companionTurnContext{TimeZone: "Asia/Singapore", Locale: "zh-Hans", DeviceTools: []string{"plan_route"}}}
	user := "帮我做京都岚山（Arashiyama Kyoto）一日游攻略，用一次多平台查询查小红书、X、B站旅行经验，中文查京都岚山，英文用 Arashiyama Kyoto，选两三个有证据的景点，给原帖链接。用路线工具查从JR嵯峨岚山站到天龙寺的步行路线。如果来源或路线不可用，直接说明，不必重复查询。"
	fixture := os.Getenv("ROAMORROW_ROUTE_FIXTURE") == "1"
	if fixture {
		seedTravelRoutes(t, s, key.owner, 1)
		state.Context.MultiStop = true
		state.Context.DeviceTools = append(state.Context.DeviceTools, "check_visit_history")
		user = "做京都（Kyoto）一日游攻略。先用一次搜索对比小红书、X、B站的京都旅行经验，附原帖链接，再查我存过的路线和过去90天到访，按原名比对京都塔、锦市场和清水寺，哪些有到访证据？最后用一次路线规划工具核实从京都站经京都塔到锦市场的步行路线，写出两段和合计分钟数。"
	}
	if fixture && os.Getenv("ROAMORROW_GUIDE_AUTO") == "1" {
		user = "我一个人去京都（Kyoto）玩一天，上午从京都站出发，经京都塔步行去锦市场，下午想去清水寺。结合过去90天我去过的地方和以往行程，给一份带出处的攻略，标出上午两段步行和总用时。"
	}
	if fixture && os.Getenv("ROAMORROW_GUIDE_DEEP") == "1" {
		user = "请给我深度调研一份京都（Kyoto）独行三日攻略，参考小红书、X、B站的当地旅行经验和官方网站，贴出链接。第一天上午从京都站经京都塔步行到锦市场，用路线规划查这两段的用时和总计，下午去清水寺。第二天想去岚山、天龙寺和嵯峨野小火车，第三天比较伏见稻荷和宇治平等院，晚上回京都站。结合过去90天我去过的地方和我保存的路线判断哪里值得重游。按景点核实时间和预约要求，比较交通选择。给出逐日行程、雨天备选、可能踩的坑和没能证实的地方。"
	}
	store := s.companionRuns
	if _, err := store.create(ctx, key, "33333333-3333-4333-8333-333333333333", user, state.Context, s.now().UTC()); err != nil {
		t.Fatal(err)
	}
	var answer companionResult
	for {
		run, err := store.claim(ctx, s.now().UTC())
		if err != nil || run == nil || run.key != key {
			t.Fatalf("test requires a dedicated empty queue: %v", err)
		}
		s.processCompanionRun(ctx, *run)
		row, err := store.read(ctx, key, s.now().UTC())
		if err != nil {
			t.Fatal(err)
		}
		if row.Status == "waiting" && row.Pending != nil {
			t.Logf("waiting for %s", row.Pending.Name)
			receipt := json.RawMessage(`{"status":"unavailable","error":"no_test_device"}`)
			if fixture {
				receipt = syntheticTravelReceipt(t, *row.Pending)
			}
			if _, err := store.submitDeviceResult(ctx, key, row.Pending.CallID, row.Pending.Name, receipt, s.now().UTC()); err != nil {
				t.Fatal(err)
			}
			continue
		}
		if row.Status != "completed" || row.Result == nil {
			t.Fatalf("failed run %s %s", row.Status, row.Failure)
		}
		answer = *row.Result
		for _, step := range answer.Trace {
			t.Logf("%s %s", step.Name, step.Status)
		}
		break
	}
	covered := map[string]bool{}
	for _, u := range answer.Sources {
		for _, host := range []string{"xiaohongshu.com", "x.com", "bilibili.com"} {
			if strings.Contains(u, host) {
				covered[host] = true
			}
		}
	}
	fmt.Println("public response:", answer.Reply)
	t.Logf("coverage=%v sources=%d", covered, len(answer.Sources))
	if fixture {
		for name, status := range map[string]string{"get_recent_routes": "ok", "check_visit_history": "partial", "plan_route": "ok"} {
			if !slices.ContainsFunc(answer.Trace, func(c companionTrace) bool { return c.Name == name && c.Status == status }) {
				t.Errorf("missing %s receipt", name)
			}
		}
		if !strings.Contains(answer.Reply, "37") || !strings.Contains(answer.Reply, "京都塔") || !answer.readPrivateRecords() {
			t.Error("missing evidence or privacy marker")
		}
	}
	if fixture && os.Getenv("ROAMORROW_LIVE_TAVILY") != "" && !covered["xiaohongshu.com"] {
		t.Error("missing Xiaohongshu coverage")
	}
	cited := 0
	citedPlatforms := map[string]bool{}
	for _, u := range answer.Sources {
		if strings.HasPrefix(u, "https://") && strings.Contains(answer.Reply, u) {
			cited++
			for _, host := range []string{"xiaohongshu.com", "x.com", "bilibili.com"} {
				if strings.Contains(u, host) {
					citedPlatforms[host] = true
				}
			}
		}
	}
	t.Logf("links in answer=%d social platforms cited=%d", cited, len(citedPlatforms))
	if fixture && len(citedPlatforms) < 2 {
		t.Error("the guide did not cite multiple platforms")
	}
	if len(covered) < 2 || len(answer.Reply) == 0 || cited == 0 {
		t.Fatal("multi-source goal incomplete")
	}
}

func applyTravelReceipt(state *companionCheckpoint, receipt json.RawMessage) {
	state.Transcript = append(state.Transcript, ChatMsg{Role: "tool", ToolCallID: state.Pending.CallID, Content: string(receipt)})
	state.recordDeviceReceipt(state.Pending.Name, receipt)
	state.Pending = nil
}

// Synthetic stops, durations and account history are never persisted or sent to a map service.
func syntheticTravelReceipt(t *testing.T, pending companionPendingTool) json.RawMessage {
	t.Helper()
	var args struct {
		Places, Waypoints   []string
		Origin, Destination string
	}
	if json.Unmarshal(pending.Arguments, &args) != nil {
		t.Fatal("invalid device request")
	}
	switch pending.Name {
	case "check_visit_history":
		i := slices.Index(args.Places, "京都塔")
		if i < 0 {
			return json.RawMessage(`{"status":"partial","coverage":"saved_visit_labels_only","matched_indices":[]}`)
		}
		return json.RawMessage(fmt.Sprintf(`{"status":"partial","coverage":"saved_visit_labels_only","matched_indices":[%d]}`, i))
	case "plan_route":
		if !strings.Contains(args.Origin, "京都") || len(args.Waypoints) != 1 || !strings.Contains(args.Waypoints[0], "京都塔") || !strings.Contains(args.Destination, "锦市场") && !strings.Contains(args.Destination, "錦市場") {
			t.Log("additional route outside the fixture, returning unavailable")
			return json.RawMessage(`{"status":"unavailable","error":"route_unavailable"}`)
		}
		return json.RawMessage(`{"status":"ok","mode":"walk","duration_s":2220,"legs":[{"from":"京都站","to":"京都塔","duration_s":300},{"from":"京都塔","to":"锦市场","duration_s":1920}]}`)
	default:
		t.Fatal("unexpected device tool")
	}
	return nil
}

func TestTravelNegotiatesRouteAndProtectsPrivateResults(t *testing.T) {
	device := []string{"plan_route", "check_visit_history"}
	for _, multi := range []bool{false, true, false} {
		ctx := companionTurnContext{DeviceTools: device, MultiStop: multi}
		b, _ := json.Marshal(companionToolSpecs(ctx, nil))
		if strings.Contains(string(b), "waypoints") != multi {
			t.Fatal("schema leaked across device versions")
		}
		checkpoint := &companionCheckpoint{Context: ctx}
		if validTravelDeviceArguments(checkpoint, "plan_route", json.RawMessage(`{"waypoints":["京都塔"],"destination":"锦市场"}`), "") != multi {
			t.Fatal("a legacy phone would skip intermediate stops")
		}
		for _, bad := range []string{`{"places":["private"]}`, `{"places":["京都塔"],"days":0}`, `{"places":["京都塔"],"days":3651}`, `{"places":["京都塔"],"extra":true}`} {
			if validTravelDeviceArguments(checkpoint, "check_visit_history", json.RawMessage(bad), "京都塔") {
				t.Fatal("invalid visit probe accepted")
			}
		}
	}
	ran := 0
	stubCompanionServerTool(t, "get_recent_routes", &ran)
	model := &scriptedModel{responses: []ChatResponse{
		{ToolCalls: []ToolCallReq{companionTestCall("saved", "get_recent_routes", "{}")}},
		{ToolCalls: []ToolCallReq{companionTestCall("visits", "check_visit_history", `{"places":["京都塔","锦市场"],"days":90}`)}},
		{ToolCalls: []ToolCallReq{companionTestCall("blocked", "web_search", `{"query":"private"}`)}},
		{ToolCalls: []ToolCallReq{companionTestCall("route", "plan_route", `{"origin":"京都站","waypoints":["京都塔"],"destination":"锦市场"}`)}},
		{Content: "done"},
	}}
	s := newCompanionLoopServer(model)
	s.cfg.TikHubAPIKey = "test"
	state := companionCheckpoint{Context: companionTurnContext{DeviceTools: device, MultiStop: true}}
	save := func(companionCheckpoint) error { return nil }
	run := func() (companionResult, error) {
		return s.runCompanionTurn(context.Background(), Identity{ID: "fixture"}, &state, nil, "京都站、京都塔、锦市场", save, save)
	}
	for _, want := range []string{"check_visit_history", "plan_route"} {
		if _, err := run(); err != errCompanionWaiting || state.Pending == nil || state.Pending.Name != want {
			t.Fatalf("expected %s pending, err=%v", want, err)
		}
		raw, err := json.Marshal(state)
		state = companionCheckpoint{}
		if err != nil || json.Unmarshal(raw, &state) != nil {
			t.Fatal("checkpoint could not be restored")
		}
		applyTravelReceipt(&state, syntheticTravelReceipt(t, *state.Pending))
		if !strings.Contains(companionSystemPrompt(state.Context, s.availableCompanionTools(state.Context), device), "original posts") {
			t.Fatal("lost attribution instructions on resume")
		}
		if slices.ContainsFunc(s.availableCompanionTools(state.Context), publicCompanionLookup) {
			t.Fatal("public tool available after history read")
		}
	}
	reply, err := run()
	if err != nil || ran != 1 || !reply.readPrivateRecords() || !strings.Contains(toolAnswer(state.Transcript, "blocked"), "tool_unavailable") || !strings.Contains(toolAnswer(state.Transcript, "route"), "2220") {
		t.Fatalf("invalid continuation: %v", err)
	}
}

func TestSocialIndexedNotesRequireRelevantCanonicalEvidence(t *testing.T) {
	got := indexedTravelNotes([]webSearchResult{
		{Title: "Kyoto", URL: "https://www.xiaohongshu.com/explore/a?tracking=1"},
		{Title: "Kyoto again", URL: "https://xiaohongshu.com/discovery/item/a"},
		{Title: "Osaka", URL: "https://xiaohongshu.com/explore/b"},
		{Title: "Kyoto", URL: "https://www.xiaohongshu.com.example.org/explore/c"},
		{Title: "Kyoto", URL: "https://xiaohongshu.com/user/profile/d"},
		{Title: "walk", Content: "Kyoto tower", URL: "https://xiaohongshu.com/discovery/item/e"},
	}, "Kyoto")
	if len(got) != 2 || strings.Contains(got[0].URL, "?") || !strings.HasSuffix(got[1].URL, "/e") {
		t.Fatalf("bad indexed posts %+v", got)
	}
}

func TestTravelRuntimeDefaultsAndDSHOnly(t *testing.T) {
	t.Setenv("HARNESS_DAILY_BRIEF_WORKER_URL", "http://agent-worker:4368")
	t.Setenv("HARNESS_DAILY_BRIEF_WORKER_TOKEN", strings.Repeat("w", 32))
	for _, scenario := range [][3]string{{"openai_agents", "", "dsh_openai"}, {"deepseek", "", "dsh_deepseek"}, {"", "", "dsh_deepseek"}, {"deepseek", "dsh_openai", "dsh_openai"}} {
		t.Setenv("HARNESS_MODEL_PROVIDER", scenario[0])
		t.Setenv("HARNESS_COMPANION_RUNTIME", scenario[1])
		cfg, err := LoadConfig()
		if err != nil || cfg.CompanionRuntime != scenario[2] {
			t.Fatalf("wrong new session runtime %s err=%v", cfg.CompanionRuntime, err)
		}
	}
	t.Setenv("HARNESS_COMPANION_RUNTIME", "legacy")
	if _, err := LoadConfig(); err == nil {
		t.Fatal("new legacy runs must not be enabled")
	}
	t.Setenv("HARNESS_COMPANION_RUNTIME", "dsh_openai")
	t.Setenv("HARNESS_DAILY_BRIEF_WORKER_URL", "http://public.example.org")
	if _, err := LoadConfig(); err == nil {
		t.Fatal("insecure peer accepted")
	}
}

func prepareTravelAccount(t *testing.T, s *Server) companionKey {
	t.Helper()
	db := companionTestPostgres(t)
	key := companionKey{"cc330000-0000-4000-8000-0000000000dd", "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"}
	companionClearOwner(t, db, key.owner)
	if _, err := db.Exec(`INSERT INTO harness.accounts(id,email,email_verified_at,password_hash)
	VALUES ($1,'dsh-research@example.invalid',now(),'test-only')`, key.owner); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		companionClearOwner(t, db, key.owner)
		if _, err := db.Exec("DELETE FROM harness.accounts WHERE id=$1", key.owner); err != nil {
			t.Error(err)
		}
	})
	store := NewPostgresStore(db)
	s.store = store
	s.crypto = newCompanionTestCipher(t)
	s.companionRuns = &companionRunStore{postgres: store, cipher: s.crypto}
	s.accountAuth = &firstPartyAuth{db: db}
	return key
}

func seedTravelRoutes(t *testing.T, s *Server, owner string, count int) {
	t.Helper()
	tx, err := s.accountAuth.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	now := s.now().UTC()
	for i := 0; i < count; i++ {
		route := companionRoute{ID: fmt.Sprintf("route-%03d", i), Title: "东山慢行", StartedAt: now.Add(-time.Duration(i+1) * 24 * time.Hour), Mode: "walk", Destination: &companionRoutePlace{Name: "清水寺", Latitude: 35, Longitude: 135}}
		if err := s.storeCompanionRoute(context.Background(), tx, owner, route, now); err != nil {
			t.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
}

func TestPostgresTravelResearchMeterAndResume(t *testing.T) {
	s := NewServer(Config{TavilyAPIKey: "synthetic"}, nil, nil)
	key := prepareTravelAccount(t, s)
	ctx := context.Background()
	env := &toolEnv{s: s, ident: Identity{ID: key.owner}, forModel: true, companion: &companionTurnContext{}}
	s.webSearchClient.Transport = travelRoundTrip(func(*http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"results":[]}`))}, nil
	})
	for i := 0; i < 101; i++ {
		if _, err := env.companionWebSearch(ctx, "Kyoto"); err != nil {
			t.Fatalf("search %d: %v", i+1, err)
		}
	}
	var count int
	if err := s.accountAuth.db.QueryRow("SELECT sum(calls) FROM harness.companion_research_usage WHERE account_id=$1", key.owner).Scan(&count); err != nil || count != 101 {
		t.Fatalf("meter %d err=%v", count, err)
	}
	seedTravelRoutes(t, s, key.owner, 21)
	for _, tc := range []struct {
		offset, want int
		more         bool
	}{{0, 20, true}, {20, 1, false}} {
		r, err := toolGetRecentRoutes.run(ctx, env, json.RawMessage(fmt.Sprintf(`{"limit":20,"offset":%d}`, tc.offset)))
		if err != nil || r.Status != "ok" {
			t.Fatalf("read routes %v %s", err, r.Status)
		}
		page := r.Data.(map[string]any)
		encoded, _ := json.Marshal(page)
		if page["count"] != tc.want || page["partial"] != tc.more || strings.Contains(string(encoded), "latitude") || strings.Contains(string(encoded), "longitude") {
			t.Fatal("incorrect route projection")
		}
	}
	store := s.companionRuns
	if _, err := store.create(ctx, key, "33333333-3333-4333-8333-333333333333", "Kyoto", companionTurnContext{MultiStop: true}, s.now().UTC()); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 12; i++ {
		run, err := store.claim(ctx, s.now().UTC())
		if err != nil || run == nil || run.key != key || run.checkpoint.DeviceResumes != i {
			t.Fatalf("resume %d: %v", i, err)
		}
		state := *run.checkpoint
		state.Runtime = "dsh_openai"
		id := fmt.Sprintf("step-%d", i)
		state.Pending = &companionPendingTool{CallID: id, Name: "plan_route", Arguments: json.RawMessage(`{"destination":"Kyoto"}`)}
		if err := store.wait(ctx, *run, s.now().UTC(), state); err != nil {
			t.Fatal(err)
		}
		receipt := json.RawMessage(`{"status":"ok","duration_s":300}`)
		other := key
		other.owner = "cc330000-0000-4000-8000-000000000000"
		if _, err := store.submitDeviceResult(ctx, other, id, "plan_route", receipt, s.now().UTC()); err == nil {
			t.Fatal("accepted another owner")
		}
		if _, err := store.submitDeviceResult(ctx, key, id, "plan_route", receipt, s.now().UTC()); err != nil {
			t.Fatal(err)
		}
		if _, err := store.submitDeviceResult(ctx, key, id, "plan_route", receipt, s.now().UTC()); err == nil {
			t.Fatal("accepted duplicate receipt")
		}
	}
	run, err := store.claim(ctx, s.now().UTC())
	if err != nil || run == nil || run.checkpoint.Runtime != "dsh_openai" || run.checkpoint.DeviceResumes != 12 || len(run.checkpoint.Transcript) != 12 {
		t.Fatalf("lost progress %v", err)
	}
}

func TestTravelCatalogAndRouteAfterExtraLookup(t *testing.T) {
	s := NewServer(Config{}, nil, nil)
	for _, name := range []string{"search_travel_posts", "web_search", "find_local_events", "get_city_kit"} {
		if slices.Contains(s.companionCatalog("fixture")["server"], name) {
			t.Errorf("advertised disabled tool %s", name)
		}
	}
	s.cfg.TikHubAPIKey = "fixture"
	if !slices.Contains(s.companionCatalog("fixture")["server"], "search_travel_posts") {
		t.Fatal("missing social research tool")
	}
	var state companionCheckpoint
	verified := json.RawMessage(`{"status":"ok","duration_s":2220}`)
	state.recordDeviceReceipt("plan_route", verified)
	state.recordDeviceReceipt("plan_route", json.RawMessage(`{"status":"unavailable"}`))
	if state.Cards == nil || string(state.Cards.Route) != string(verified) {
		t.Fatal("failure erased the verified route")
	}
}
