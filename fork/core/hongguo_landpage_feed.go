package core

// 红果推荐流 landpage 线路（复用核心既有签名链）：
// 官方推荐流的真数据源是 POST /reading/distribution/category/landpage/v/，
// 真机抓包要点（对照 HGTV 原生版分支的实现）：
//   1. body 为固定键序 JSON，首层 req_type=default、翻页 only_content，limit=100；
//   2. body 必须整体 gzip（明文恒返回 200+0 字节），Content-Encoding: gzip，
//      x-ss-stub / X-Gorgon / X-Argus 绑定 gzip 后字节（signHongguoPlayerRequest 采用 body 参数自动对齐）；
//   3. query 需覆写 channel=69310258a（版本族已是 7.3.5.32/73532，与默认一致）；
//   4. host 轮换 sinfonlineb → a → c → fqnovel。
// 返回解析复用 hongguoDramaFromAny（video_data[].video_detail），
// 翻页游标 offset/session_id/has_more 的语义与 bookmall 一致，上层 nativeRecommendations 无需改动。

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const (
	hongguoLandpagePath           = "/reading/distribution/category/landpage/v/"
	hongguoLandpageChannel        = "69310258a"
	hongguoLandpagePageSize       = 100
	hongguoLandpageMaxSessionSize = 4096
	// 整页重复时最多自动推进的页数，防止游标异常时无限请求。
	hongguoLandpageMaxAdvances = 3
)

// landpage 请求主机按顺序轮换；sinfonlineb 与现有 hongguoAppBaseURL 相同。
var hongguoLandpageHosts = []string{
	"api5-normal-sinfonlineb.fqnovel.com",
	"api5-normal-sinfonlinea.fqnovel.com",
	"api5-normal-sinfonlinec.fqnovel.com",
	"api5-normal-lf.fqnovel.com",
}

// hongguoLandpageFeed 拉取一页真正的推荐流。
// landpage 是扁平 offset 流：某一页可能整页都是已看过的剧（游标推进了但无新内容）。
// 引擎层把「本页无新剧 + 还有更多」当作异常拒绝推进，因此这里沿用 bookmall
// 「继续翻页直到取到新剧」的策略：整页重复就自动推进 offset 再取一页，直到
// 取到新剧、服务端说没有更多、或达到安全上限，避免换一批时卡在原地。
func (downloader *Downloader) hongguoLandpageFeed(ctx context.Context, offset int, sessionID string) (hongguoRecommendationPage, error) {
	page := hongguoRecommendationPage{Dramas: []Drama{}}
	currentOffset, currentSession := offset, sessionID
	for attempt := 0; attempt < hongguoLandpageMaxAdvances; attempt++ {
		result, err := downloader.hongguoLandpagePage(ctx, currentOffset, currentSession)
		if err != nil {
			return page, err
		}
		if len(result.Dramas) > 0 {
			return result, nil
		}
		// 整页都是重复剧：推进到下一页继续取；没有更多或游标不再前进就收尾。
		if !result.HasMore || result.NextOffset <= currentOffset {
			return result, nil
		}
		currentOffset, currentSession = result.NextOffset, result.SessionID
	}
	return page, errors.New("landpage 暂时没有新的推荐，已保留上次位置")
}

// hongguoLandpagePage 发起一次 landpage 请求并解析。
func (downloader *Downloader) hongguoLandpagePage(ctx context.Context, offset int, sessionID string) (hongguoRecommendationPage, error) {
	page := hongguoRecommendationPage{Dramas: []Drama{}}
	if offset < 0 || offset > 1_000_000 || len(sessionID) > hongguoLandpageMaxSessionSize {
		return page, errors.New("推荐分页参数无效，请重新获取")
	}
	isFirst := offset == 0 && sessionID == ""
	reqType := "only_content"
	needPanel := false
	if isFirst {
		reqType = "default"
		needPanel = true
	}
	// 固定键序 JSON（服务端样例对齐；不能用 map + encoding/json，键序会乱）。
	bodyPlain := []byte(`{"filter_ids":"","req_scene":"default","offset":` + strconv.Itoa(offset) +
		`,"need_selector_panel":` + strconv.FormatBool(needPanel) +
		`,"limit":` + strconv.Itoa(hongguoLandpagePageSize) +
		`,"select_items":{"genre":[],"sort":["hot_score"]},` +
		`"session_id":"` + sessionID + `",` +
		`"req_type":"` + reqType + `",` +
		`"client_req_type":3}`)
	var body bytes.Buffer
	writer := gzip.NewWriter(&body)
	if _, err := writer.Write(bodyPlain); err != nil {
		return page, err
	}
	if err := writer.Close(); err != nil {
		return page, err
	}

	var lastErr error = errors.New("landpage 未接通")
	for _, host := range hongguoLandpageHosts {
		result, err := downloader.hongguoLandpageRequest(ctx, host, body.Bytes())
		if err != nil {
			if ctx.Err() != nil {
				return page, err
			}
			lastErr = err
			continue
		}
		return parseHongguoLandpage(result, offset, sessionID)
	}
	return page, lastErr
}

// 带签名（v1 链，与详情等接口一致）发起一次 landpage 请求。
func (downloader *Downloader) hongguoLandpageRequest(ctx context.Context, host string, body []byte) (map[string]any, error) {
	if err := downloader.ensureHongguoDevice(ctx, false, ""); err != nil {
		return nil, err
	}
	client := downloader.hongguoClient()
	client.mu.Lock()
	deviceID, installID, _ := client.deviceLocked(false)
	client.mu.Unlock()
	query := hongguoAppQuery(deviceID, installID)
	query.Set("channel", hongguoLandpageChannel)
	request, err := http.NewRequestWithContext(ctx, http.MethodPost,
		"https://"+host+hongguoLandpagePath, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", hongguoAppUserAgent)
	request.Header.Set("Accept", "application/json")
	request.Header.Set("X-XS-From-Web", "0")
	request.Header.Set("Sdk-Version", "2")
	request.Header.Set("Content-Type", "application/json; charset=utf-8")
	request.Header.Set("Content-Encoding", "gzip")
	response, err := downloader.doPreparedCatalogRequest(request, 20*time.Second, func(prepared *http.Request) {
		now := time.Now()
		query.Set("_rticket", strconv.FormatInt(now.UnixMilli(), 10))
		prepared.URL.RawQuery = query.Encode()
		signHongguoPlayerRequest(prepared, body, now)
	})
	if err != nil {
		return nil, err
	}
	content, readErr := io.ReadAll(io.LimitReader(response.Body, providerMaxBodyBytes+1))
	response.Body.Close()
	if readErr != nil {
		return nil, readErr
	}
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("landpage HTTP %d", response.StatusCode)
	}
	if len(content) == 0 || len(content) > providerMaxBodyBytes {
		return nil, errors.New("landpage 未返回有效数据")
	}
	var result map[string]any
	decoder := json.NewDecoder(bytes.NewReader(content))
	decoder.UseNumber()
	if err := decoder.Decode(&result); err != nil || result == nil {
		return nil, errors.New("landpage 返回格式异常")
	}
	code := firstNonEmpty(mapString(result, "code", "Code", "status_code"), mapString(nestedMap(result, "BaseResp"), "StatusCode"))
	if code != "" && code != "0" {
		return nil, fmt.Errorf("landpage 暂不可用（%s）", truncate(code, 20))
	}
	return result, nil
}

// 解析 landpage 响应：video_data[]（兼容 video_detail 包裹）+ 翻页游标。
// session_id 依序取 data.session_id / 顶层 / data.recommend_info.normal_session_id，缺失沿用回传值。
func parseHongguoLandpage(result map[string]any, requestOffset int, requestSession string) (hongguoRecommendationPage, error) {
	page := hongguoRecommendationPage{Dramas: []Drama{}, NextOffset: requestOffset, SessionID: requestSession}
	data := nestedMap(result, "data")
	rows, valid := data["video_data"].([]any)
	if !valid {
		rows, valid = nestedMap(result, "data")["video_data"].([]any)
	}
	if !valid {
		return page, errors.New("landpage 数据格式异常，已保留上次位置")
	}
	seen := make(map[string]bool)
	for _, row := range rows {
		item, _ := row.(map[string]any)
		if detail, _ := item["video_detail"].(map[string]any); len(detail) > 0 {
			item = detail
		}
		drama := hongguoDramaFromAny(item, "")
		if drama.ID == "" {
			continue
		}
		id := strings.TrimPrefix(drama.ID, "hongguo:")
		if seen[id] {
			continue
		}
		seen[id] = true
		page.Dramas = append(page.Dramas, drama)
	}
	hasMore, paginationOK := data["has_more"].(bool)
	if !paginationOK {
		hasMore, paginationOK = result["has_more"].(bool)
	}
	if !paginationOK {
		hasMore = len(page.Dramas) > 0
	}
	next, parseErr := strconv.Atoi(mapString(data, "next_offset"))
	if parseErr != nil {
		next = requestOffset + len(page.Dramas)
	}
	session := firstNonEmpty(mapString(data, "session_id"), mapString(result, "session_id"))
	if session == "" {
		if ri := nestedMap(data, "recommend_info"); ri != nil {
			session = firstNonEmpty(mapString(ri, "normal_session_id"), mapString(ri, "session_id"))
		}
	}
	if session == "" {
		session = requestSession
	}
	if len(session) > hongguoLandpageMaxSessionSize {
		return page, errors.New("landpage 分页标记无效")
	}
	if hasMore && next <= requestOffset {
		next = requestOffset + max(len(page.Dramas), 1)
	}
	page.NextOffset, page.SessionID, page.HasMore = next, session, hasMore
	return page, nil
}
