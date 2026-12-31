local urlparse = require("socket.url")
local https = require("ssl.https")
local cjson = require("cjson")
local cjson_safe = require("cjson.safe")
local utf8 = require("utf8")
local html_entities = require("htmlEntities")
local openssl_digest = require("openssl.digest")
local basexx = require("basexx")

math.randomseed(os.time())

local item_dir = os.getenv("item_dir")
local warc_file_base = os.getenv("warc_file_base")
local item_type = nil
local item_name = nil
local item_value = nil

local url_count = 0
local tries = 0
local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local logged_response = false
local status_code = 0

local discovered_outlinks = {}
local discovered_items = {}
local discovered_media = {}
local bad_items = {}
local ids = {}

local retry_url = false
local context = {}

local item_patterns = {
  ["^https?://www%.adic%.or%.kr/ad/all/list%.json%?ukey=([0-9]+)$"] = "ad",
  ["^https?://www%.adic%.or%.kr/ad/[^%?]+/show%.[a-z]+%?ukey=([0-9]+)"] = "ad",
  ["^https?://www%.adic%.or%.kr/journal/column/list%.json%?ukey=([0-9]+)$"] = "column",
  ["^https?://www%.adic%.or%.kr/journal/column/show%.[a-z]+%?ukey=([0-9]+)"] = "column",
  ["^https?://www%.adic%.or%.kr/journal/column/index%.ojsp%?ukey=([0-9]+)$"] = "edition",
  ["^https?://www%.adic%.or%.kr/lit/all/list%.do%?ukey=([0-9]+)$"] = "lit",
  ["^https?://www%.adic%.or%.kr/lit/[a-z]+/show%.[a-z]+%?ukey=([0-9]+)"] = "lit",
  ["^https?://www%.adic%.or%.kr/lit/journal/getMonthList%.json%?sourceUkey=([0-9]+)&pyear=([0-9]+)&pissue=([^&]+)$"] = "issue",
  ["^https?://(m%.ad%.co%.kr/[^/%?]+%.js%?v=.+)$"] = "media",
  ["^https?://(m%.ad%.co%.kr/static/.+)$"] = "media",
  ["^https?://(www%.adic%.or%.kr/images/.+)$"] = "media",
  ["^https?://(www%.adic%.or%.kr/scripts/.+)$"] = "media",
  ["^https?://(www%.adic%.or%.kr/styles/.+)$"] = "media",
  ["^https?://(www%.adic%.or%.kr/fonts/.+)$"] = "media",
  ["^https?://(static%.ad%.co%.kr/.+)$"] = "media",
  ["^https?://(img%.adic%.co%.kr/.+)$"] = "media",
  ["^https?://(thumb%.ad%.co%.kr/.+)$"] = "media",
  ["^https?://(data%.ad%.co%.kr/.+)$"] = "media",
  ["^https?://(data%.adic%.co%.kr/.+)$"] = "media"
}

abort_item = function(item)
  abortgrab = true
  if not item then
    item = item_name
  end
  if not bad_items[item] then
    io.stdout:write("Aborting item " .. item .. ".\n")
    io.stdout:flush()
    bad_items[item] = true
  end
end

kill_grab = function(item)
  io.stdout:write("Aborting crawling.\n")
  io.stdout:flush()
  killgrab = true
end

read_file = function(file)
  if file then
    local f = assert(io.open(file, "rb"))
    local body = f:read("*all")
    f:close()
    return body
  else
    return ""
  end
end

processed = function(url)
  if downloaded[url] or addedtolist[url] then
    return true
  end
  return false
end

discover_item = function(target, item)
  if item ~= item_name and not target[item] then
    target[item] = true
    return true
  end
  return false
end

percent_encode_url = function(newurl)
  local encoded = string.gsub(newurl, "(.)", function(c)
    local b = string.byte(c)
    if b < 32 or b > 126 then
      return string.format("%%%02X", b)
    end
    return c
  end)
  return encoded
end

find_item = function(url)
  for pattern, type_ in pairs(item_patterns) do
    local value, year, issue = string.match(url, pattern)
    if value then
      if type_ == "issue" then
        value = value .. ":" .. year .. ":" .. urlparse.unescape(issue)
      end
      return {
        ["value"]=value,
        ["type"]=type_
      }
    end
  end
end

set_item = function(url)
  if ids[url] then
    return nil
  end
  local found = find_item(url)
  if found then
    local new_item_type = found["type"]
    local new_item_value = found["value"]
    local new_item_name = new_item_type .. ":" .. new_item_value
    if new_item_name ~= item_name then
      ids = {}
      addedtolist = {}
      context = {}
      item_value = new_item_value
      item_type = new_item_type
      ids[url] = true
      abortgrab = false
      tries = 0
      retry_url = false
      item_name = new_item_name
      print("Archiving item " .. item_name)
    end
  end
end

allowed = function(url, parent)
  if ids[url] then
    return true
  end

  local lower = string.lower(url)

  if string.match(lower, "^https?://www%.googletagmanager%.com/")
    or string.match(lower, "^https?://matomo%.dev%.voluto%.net/") then
    return false
  end

  local found = find_item(url)
  if found then
    local target = discovered_items
    if found["type"] == "media" then
      if string.match(lower, "/$")
        or string.match(lower, "/null$")
        or string.match(lower, "/ad/[a-z]+$")
        or string.match(lower, "/article$")
        or string.match(lower, "/ad/t/old$")
        or string.match(lower, "/ad/foreign/t$")
        or string.match(lower, "/mul/radio/thumbs/sound%.gif$") then
        return false
      end
      if string.match(lower, "^https?://m%.ad%.co%.kr/")
        and item_type ~= "media" then
        return false
      end
      target = discovered_media
    end
    discover_item(target, percent_encode_url(found["type"] .. ":" .. found["value"]))
    return false
  end

  if not string.match(lower, "^https?://[^/]*%.adic%.or%.kr/")
    and not string.match(lower, "^https?://[^/]*%.ad%.co%.kr/")
    and not string.match(lower, "^https?://[^/]*%.adic%.co%.kr/") then
    discover_item(discovered_outlinks, string.match(percent_encode_url(url), "^([^%s]+)"))
  end

  return false
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

decode_codepoint = function(newurl)
  newurl = string.gsub(
    newurl, "\\[uU]([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])",
    function(s)
      return utf8.char(tonumber(s, 16))
    end
  )
  return newurl
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}
  local html = nil

  if abortgrab or context["empty"] then
    return {}
  end

  downloaded[url] = true

  local function fix_case(newurl)
    if not string.match(newurl, "^https?://[^/]") then
      return newurl
    end
    if string.match(newurl, "^https?://[^/]+$") then
      newurl = newurl .. "/"
    end
    local a, b = string.match(newurl, "^(https?://[^/]+/)(.*)$")
    return string.lower(a) .. b
  end

  local function check(newurl, body_data, referer)
    if not newurl then
      newurl = ""
    end
    newurl = html_entities.decode(decode_codepoint(newurl))
    newurl = string.gsub(newurl, "\\/", "/")
    newurl = string.match(newurl, "^%s*(.-)%s*$")
    newurl = fix_case(newurl)
    if not string.match(newurl, "^https?://")
      or string.match(newurl, "[%s\\\"<>]") then
      return nil
    end
    local url = string.match(newurl, "^([^#]+)")
    url = string.gsub(url, "%?$", "")
    local url_ = url
    while string.match(url_, "&amp;") do
      url_ = string.gsub(url_, "&amp;", "&")
    end
    local key = (body_data and "POST" or "GET") .. "\0" .. url_ .. "\0" .. (body_data or "")
    if not processed(key)
      and (body_data or not processed(url_))
      and allowed(url_) then
      local url_data = {
        url=url_,
        headers={}
      }
      if body_data then
        url_data["body_data"] = body_data
        url_data["method"] = "POST"
      end
      if string.match(url_, "^https://api%-adic%.ad%.co%.kr/api/v1/") then
        url_data["headers"]["Origin"] = "https://m.ad.co.kr"
        url_data["headers"]["Referer"] = "https://m.ad.co.kr/"
        if body_data then
          url_data["headers"]["Content-Type"] = "application/json"
          url_data["headers"]["Accept"] = "application/json, text/plain, */*"
        end
      elseif body_data then
        url_data["headers"]["Origin"] = "https://www.adic.or.kr"
        url_data["headers"]["Referer"] = referer
        url_data["headers"]["Content-Type"] = "application/x-www-form-urlencoded"
        url_data["headers"]["X-Requested-With"] = "XMLHttpRequest"
        if string.match(url_, "%.json$") then
          url_data["headers"]["Accept"] = "application/json, text/javascript, */*; q=0.01"
        end
      end
      table.insert(urls, url_data)
      addedtolist[key] = true
      addedtolist[url_] = true
      addedtolist[url] = true
      return true
    end
  end

  local function checknewurl(newurl)
    if not newurl then
      newurl = ""
    end
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    if string.match(newurl, "^https?:////") then
      newurl = string.gsub(newurl, ":////", "://")
      check(newurl)
    elseif string.match(newurl, "^https?://") then
      check(newurl)
    elseif string.match(newurl, "^https?:\\/\\?/") then
      newurl = string.gsub(newurl, "\\", "")
      check(newurl)
    elseif string.match(newurl, "^//") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^\\/") then
      newurl = string.gsub(newurl, "\\", "")
      checknewurl(newurl)
    elseif string.match(newurl, "^/") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^%.%./") then
      if string.match(url, "^https?://[^/]+/[^/]+/") then
        check(urlparse.absolute(url, newurl))
      else
        checknewurl(string.match(newurl, "^%.%.(/.+)$"))
      end
    elseif string.match(newurl, "^%./") then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function checknewshorturl(newurl)
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    newurl = string.gsub(newurl, " ", "%%20")
    if string.match(newurl, "^%?") then
      check(urlparse.absolute(url, newurl))
    elseif not (
      string.match(newurl, "^https?:\\?/\\?//?/?")
      or string.match(newurl, "^[/\\]")
      or string.match(newurl, "^%./")
      or string.match(newurl, "^[jJ]ava[sS]cript:")
      or string.match(newurl, "^[mM]ail[tT]o:")
      or string.match(newurl, "^vine:")
      or string.match(newurl, "^android%-app:")
      or string.match(newurl, "^ios%-app:")
      or string.match(newurl, "^data:")
      or string.match(newurl, "^irc:")
      or string.match(newurl, "^%${")
    ) then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function force_check(newurl, body_data, referer)
    ids[newurl] = true
    return check(newurl, body_data, referer or url)
  end

  local function check_info(path, mobile_path)
    if not mobile_path then
      mobile_path = path
    end
    force_check("https://m.ad.co.kr/mobile/" .. mobile_path .. "/" .. item_value)
    force_check("https://api-adic.ad.co.kr/api/v1/" .. path .. "/info?ukey=" .. item_value)
  end

  local function check_comments(page)
    local detail = "show.cjsp"
    if string.match(url, "/journal/column/") then
      detail = "show.do"
    end
    local referer = urlparse.absolute(url, detail .. "?ukey=" .. item_value)
    force_check(urlparse.absolute(url, "listComment.json"), "pageNumber=" .. tostring(page) .. "&objectUkey=" .. item_value, referer)
  end

  local function check_thumbnail(path)
    check("https://thumb.ad.co.kr" .. path)
    local dir, name = string.match(path, "^(.+/[it]/)([^/]+)$")
    if dir then
      for _, size in ipairs({"l", "m", "s"}) do
        check("https://thumb.ad.co.kr" .. dir .. size .. "/" .. name)
      end
    end
  end

  if allowed(url) and status_code < 300 then
    if item_type ~= "media"
      or string.match(url .. "?", "%.css%?") then
      html = read_file(file)
    end

    if string.match(url, "^https://m%.ad%.co%.kr/static/popup_closure_notice_[0-9]+%.png") then
      force_check("https://www.adic.or.kr/images/index/" .. string.match(url, "/([^/%?]+%.png)"))
    elseif string.match(url, "^https://thumb%.ad%.co%.kr//ad/") then
      local newurl = string.gsub(url, "//ad/", "/ad/")
      force_check(newurl)
    elseif string.match(url, "/dzc_output%.xml$") then
      local xml = read_file(file)
      local width, height = string.match(xml, "<Size Width=\"([1-9][0-9]*)\" Height=\"([1-9][0-9]*)\"")
      local tile_size, format = string.match(xml, "<Image TileSize=\"([1-9][0-9]*)\"[^>]+Format=\"([a-z]+)\"")
      local min_level, max_level = string.match(xml, "<DisplayRect MinLevel=\"([0-9]+)\" MaxLevel=\"([0-9]+)\"")
      if not width or not tile_size or not min_level then
        abort_item()
        return {}
      end
      width = tonumber(width)
      height = tonumber(height)
      tile_size = tonumber(tile_size)
      min_level = tonumber(min_level)
      max_level = tonumber(max_level)
      local full_level = math.ceil(math.log(math.max(width, height)) / math.log(2))
      local zoom = string.match(url, "^(.+/)")
      check(zoom .. "SparseImageSceneGraph.xml")
      for level=min_level,max_level do
        local span = tile_size * 2 ^ (full_level - level)
        local base = zoom .. "dzc_output_files/" .. tostring(level) .. "/"
        for x=0,math.ceil(width / span) - 1 do
          for y=0,math.ceil(height / span) - 1 do
            force_check(base .. tostring(x) .. "_" .. tostring(y) .. "." .. format)
          end
        end
      end
    elseif string.match(url, "^https://data%.ad%.co%.kr/lit/[pr]/") then
      local section, ukey, extension = string.match(url, "/lit/([pr])/.+/([0-9]+)%.([a-zA-Z0-9]+)$")
      if section then
        local category = "report"
        if section == "p" then
          category = "paper"
        end
        force_check(
          "https://www.adic.or.kr/lit/" .. category .. "/download.xhr"
          .. "?objectType=L" .. string.upper(section)
          .. "&objectUkey=" .. ukey
          .. "&fileName=" .. ukey .. "." .. extension
        )
      end
    elseif (
        string.match(url, "^https://thumb%.ad%.co%.kr/ad/")
        or string.match(url, "^https://thumb%.ad%.co%.kr/lit/")
      ) and (
        string.match(url, "/t/[^/%?]+$")
        or string.match(url, "/old/thumbs/[^/]+/[^/%?]+$")
      ) then
      local newurl = string.gsub(url, "^https://thumb%.", "https://data.")
      force_check(newurl)
    elseif string.match(url, "^https://m%.ad%.co%.kr/[^/%?]+%.js%?") then
      local script = read_file(file)
      for path in string.gmatch(script, "\"(static/[^\"%s]+)\"") do
        checknewshorturl(path)
      end
    elseif string.match(url, "^https://www%.adic%.or%.kr/ad/all/list%.json%?") then
      local ad = cjson.decode(html)["adList"][1]
      local ad_type = ad["adType"]
      local path = ({
        ["B"]="inetb",
        ["C"]="cinema",
        ["D"]="design",
        ["F"]="foreign/tv",
        ["K"]="promotion",
        ["O"]="outdoor",
        ["P"]="print",
        ["Q"]="integrated",
        ["R"]="radio",
        ["S"]="newtype",
        ["T"]="tv",
        ["W"]="mobile",
        ["X"]="inet"
      })[ad_type]
      if path then
        local base = "https://www.adic.or.kr/ad/" .. path .. "/show."
        local query = "?ukey=" .. item_value
        force_check(base .. "cjsp" .. query)
        if string.match(ad_type, "^[COPRT]$") then
          force_check(base .. "do" .. query)
          force_check(base .. "vw" .. query)
        end
        if string.match(ad_type, "^[BCOPRSTX]$") then
          force_check(base .. "cjsp" .. query .. "&oid=")
        end
        if string.match(ad_type, "^[COPRTWX]$") then
          local with_oid = query .. "&oid=" .. string.gsub(ad["oid"], "|", "%%7C")
          force_check(base .. "do" .. with_oid)
          if ad_type == "T" then
            force_check(base .. "vw" .. with_oid)
          elseif ad_type == "W" then
            force_check(base .. "cjsp" .. with_oid)
          end
        end
        if not string.match(ad_type, "^[DKQ]$") then
          check_info("ad/" .. string.match(path, "^([^/]+)"))
        end
      end
    elseif string.match(url, "^https://www%.adic%.or%.kr/journal/column/list%.json%?") then
      local detail = "https://www.adic.or.kr/journal/column/show.do?ukey=" .. item_value
      force_check(detail)
      local oid = cjson.decode(html)["articleList"][1]["oid"]
      if string.match(tostring(oid), "^@[0-9]+|[0-9]+|[0-9]+$") then
        force_check(detail .. "&oid=" .. string.gsub(oid, "|", "%%7C"))
      end
      check_info("journal/column", "magazine")
    elseif string.match(url, "^https://www%.adic%.or%.kr/journal/column/show%.do%?ukey=[0-9]+$") then
      local print_url = string.match(html, "href=\"(show%.prt%?ukey=[0-9]+)\"")
      if print_url then
        force_check(urlparse.absolute(url, print_url))
      end
      check_comments(1)
      force_check("https://www.adic.or.kr/article/articleAd/listAds.json", "articleUkey=" .. item_value)
    elseif string.match(url, "^https://www%.adic%.or%.kr/.+/listComment%.json$") then
      local info = cjson.decode(html)["pageInfo"]
      for page=info["totalPages"],info["pageNumber"] + 1,-1 do
        check_comments(page)
      end
    elseif url == "https://api-adic.ad.co.kr/api/v1/ad/category/list"
      or url == "https://www.adic.or.kr/article/articleAd/listAds.json"
      or string.match(url, "^https://www%.adic%.or%.kr/ad/.+/list%.json$") then
      local json = cjson.decode(html)
      for _, row in ipairs(json["adList"] or json["resultList"]) do
        check("https://www.adic.or.kr/ad/all/list.json?ukey=" .. tostring(row["ukey"]))
      end
    elseif url == "https://www.adic.or.kr/article/articleAd/listArticles.json" then
      for _, row in ipairs(cjson.decode(html)["articleList"]) do
        if row["articleType"] == "JC" then
          check("https://www.adic.or.kr/journal/column/list.json?ukey=" .. tostring(row["ukey"]))
        end
      end
    elseif string.match(url, "^https://www%.adic%.or%.kr/lit/journal/getMonthList%.json%?") then
      local query = string.match(url, "%?(.+)")
      force_check("https://www.adic.or.kr/lit/journal/getJournal1.do", query, "https://www.adic.or.kr/lit/journal/getJournal.do?" .. string.match(query, "^([^&]+)"))
    elseif string.match(url, "^https://www%.adic%.or%.kr/lit/all/list%.do%?") then
      local section = string.match(html, "<div id=\"mainFramePanel1\">.-href=\"/lit/([a-z]+)/show%.do%?ukey=" .. item_value .. "[&\"]")
      local base = "https://www.adic.or.kr/lit/" .. section .. "/show."
      local query = "?ukey=" .. item_value
      force_check(base .. "do" .. query)
      force_check(base .. "vw" .. query)
      local oid = string.match(html, "ukey=" .. item_value .. "&oid=([^\"]+)\"")
      if oid then
        oid = string.gsub(oid, "|", "%%7C")
        force_check(base .. "do" .. query .. "&oid=" .. oid)
      end
    elseif string.match(url, "^https://www%.adic%.or%.kr/lit/[a-z]+/show%.do%?ukey=[0-9]+$") then
      local section = string.match(url, "/lit/([a-z]+)/")
      if section ~= "journal" then
        check_info("lit/" .. section)
        local file_name = string.match(html, "&fileName=([^\"]+)\"")
        if not file_name then
          file_name = item_value .. ".pdf"
        end
        local hex = string.format("%x", 10000000000 + tonumber(item_value))
        local dir = string.gsub(string.sub(hex, 2), "(..)", "/%1")
        check("https://data.ad.co.kr/lit/" .. string.sub(section, 1, 1) .. dir .. "/" .. file_name)
      end
    elseif string.match(url, "^https://www%.adic%.or%.kr/ad/.+/show%.") then
      if string.match(url, "/show%.cjsp%?ukey=[0-9]+$") then
        local related = urlparse.absolute(url, "list.json")
        local page_params = "&pageSize=6&pageNumber=1"
        local first, second = string.match(html, "category1%s*:%s*\"([0-9 ]*)\",%s*category2%s*:%s*\"([0-9 ]*)\"")
        if first then
          local query = "category1=" .. string.gsub(first, " ", "+")
            .. "&category2=" .. string.gsub(second, " ", "+")
            .. page_params
          force_check(related, query)
        end
        if string.match(html, "/article/articleAd/listArticles%.json") then
          force_check("https://www.adic.or.kr/article/articleAd/listArticles.json", "adUkey=" .. item_value)
        end
        if string.match(html, "var adType = \"[COPRTW]\"") then
          check_comments(1)
        end
        local advertiser = string.match(html, "advertiserUkey%s*:%s*\"([0-9]*)\"")
        if advertiser then
          local query = "advertiserUkey=" .. advertiser .. page_params
          force_check(related, query)
          force_check("https://www.adic.or.kr/ad/tv/list.json", query)
        end
      end
      local prefix = string.match(html, "var MEDIA_URL_PREFIX = \"([^\"]+)\"")
        or string.match(html, "var mediaSrcPrefix = \"([^\"]+)\"")
      for path in string.gmatch(html, "mediaObject%([a-zA-Z0-9_]+%+'(/[^']+)'") do
        local newurl = prefix .. path
        checknewurl(newurl)
        local dir = string.match(newurl, "(/ad/[dek]/.+/)v/[^/]+$")
        if dir then
          local file_name = string.match(html, "fileName%s*:%s*'([^']+)'")
          if file_name then
            check("https://data.ad.co.kr" .. dir .. "v/" .. file_name)
          end
          local thumbnail = string.match(html, "property=\"og:image\" content=\"[^\"]+/t/l/([^/\"]+)\"")
          if thumbnail then
            check_thumbnail(dir .. "t/" .. thumbnail)
          end
        end
      end
    elseif string.match(url, "^https://api%-adic%.ad%.co%.kr/api/v1/journal/column/info%?") then
      html = html .. "\n" .. cjson.decode(html)["content"]
    elseif string.match(url, "^https://api%-adic%.ad%.co%.kr/api/v1/.+/info%?") then
      local json = cjson.decode(html)
      local category = string.match(url, "/ad/([^/]+)/info%?")
      if category and json["category1"] and json["category2"] then
        force_check("https://api-adic.ad.co.kr/api/v1/ad/category/list",
          "{"
            .. "\"category\":\"" .. category .. "\""
            .. ",\"category1\":" .. cjson.encode(json["category1"])
            .. ",\"category2\":" .. cjson.encode(json["category2"])
            .. ",\"pageSize\":11"
          .. "}")
      end
      check(json["contentFullUrl"])
      for key, file in pairs(json) do
        if string.match(key, "File$") and file ~= cjson.null then
          local dir = string.match(file["rootPath"], "/data(/.+)$") .. file["dirId"]
          local path = dir .. "/" .. file["name"]
          path = string.gsub(path, " ", "%%20")
          if key ~= "thumbFile" then
            check("https://data.ad.co.kr" .. path)
          end
          if key == "deepzoomFile" then
            check("https://data.ad.co.kr" .. dir .. "/dzc_output.xml")
          elseif key == "thumbFile"
            or (
              key == "contentFile"
              and string.match(path, "^/ad/.+/i/[^/]+$")
            ) then
            check_thumbnail(path)
          elseif string.match(path, "^/ad/foreign/.+%.wmv$") then
            local newurl = string.gsub(path, "%.wmv$", ".mp4")
            check("https://data.ad.co.kr" .. newurl)
          end
        end
      end
    end

    if html then
      html = string.gsub(html, "//static%.ad%.co%.kr/data/", "//data.ad.co.kr/")

      for dir, name in string.gmatch(html, "//thumb%.ad%.co%.kr(/[^\"'%s<>]+/[it]/)[lms]/([^/\"'%s<>)]+)") do
        if string.match(dir, "^/article/.+/t/$")
          or string.match(dir, "^/lit/.+/t/$") then
          check_thumbnail(dir .. name)
        elseif string.match(dir, "^/article/") then
          check("https://thumb.ad.co.kr" .. dir .. name)
        end
      end

      for quote, quoted in pairs({
        ["\""]=string.gsub(html, "&[qQ][uU][oO][tT];", "\""),
        ["'"]=string.gsub(html, "&#039;", "'")
      }) do
        for newurl in string.gmatch(quoted, "([^" .. quote .. "]+)") do
          checknewurl(newurl)
        end
        for _, attribute in pairs({"href", "src", "data-src"}) do
          for newurl in string.gmatch(html, "[^%-]" .. string.gsub(attribute, "%-", "%%-") .. "=" .. quote .. "([^" .. quote .. "]+)" .. quote) do
            checknewshorturl(newurl)
          end
        end
      end
      for newurl in string.gmatch(html, "url%(%s*(.-)%s*%)") do
        newurl = string.gsub(html_entities.decode(newurl), "^[\"'](.-)[\"']$", "%1")
        checknewurl(newurl)
        checknewshorturl(newurl)
      end
      for newurl in string.gmatch(html, "<link>(.-)</link>") do
        check(string.match(newurl, "^%s*<!%[CDATA%[(.-)%]%]>%s*$") or newurl)
      end
      html = string.gsub(html, "&gt;", ">")
      html = string.gsub(html, "&lt;", "<")
      for newurl in string.gmatch(html, ">%s*([^<%s]+)") do
        checknewurl(newurl)
      end
    end
  end

  return urls
end

wget.callbacks.write_to_warc = function(url, http_stat)
  local headers = http_stat["response_headers"]["headers"]
  status_code = http_stat["statcode"]
  set_item(url["url"])

  url_count = url_count + 1
  io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
  io.stdout:flush()

  logged_response = true
  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    print("Not writing to WARC.")
    return false
  end

  retry_url = true

  if http_stat["res"] < 0
    or (http_stat["contlen"] >= 0 and http_stat["len"] ~= http_stat["contlen"]) then
    return false
  end

  local current_url = url["url"]
  if status_code ~= 200
    or http_stat["len"] == 0
    or headers["content-range"]
    or not allowed(current_url) then
    return false
  end

  local html = nil
  if item_type ~= "media" then
    html = read_file(http_stat["local_file"])
  end

  local etag = (headers["etag"] and headers["etag"][1]) or ""
  if string.match(current_url, "^https://api%-adic%.ad%.co%.kr/api/v1/") then
    local length = string.format("%x", string.len(html))
    local digest = basexx.to_base64(openssl_digest.new("sha1"):final(html))
    digest = string.gsub(digest, "=+$", "")
    if etag ~= "W/\"" .. length .. "-" .. digest .. "\"" then
      return false
    end
  elseif string.match(current_url, "^https://m%.ad%.co%.kr/mobile/") or (
      item_type == "media"
      and not string.match(current_url, "^https://www%.adic%.or%.kr/")
    ) then
    local size = string.match(etag, "^\"[0-9a-fA-F]+%-([0-9a-fA-F]+)\"$")
    if not size or tonumber(size, 16) ~= http_stat["len"] then
      return false
    end
  elseif item_type == "media" and http_stat["contlen"] < 0 then
    return false
  end

  if item_type == "media" then
    local content_type = (headers["content-type"] and string.lower(headers["content-type"][1])) or ""
    local extension = string.match(current_url .. "?", "^[^%?]*%.([a-z]+)%?")
    if string.match(content_type, "html")
      or (
        string.match(content_type, "^text/")
        and extension ~= "js"
        and extension ~= "css"
        and extension ~= "xml"
      ) then
      return false
    end
  elseif string.match(current_url, "^https://m%.ad%.co%.kr/mobile/") then
    if not string.match(html, "src=\"/mobile%-[^\"]+%.js") then
      return false
    end
  elseif current_url == "https://www.adic.or.kr/lit/journal/getJournal1.do" then
    if string.match(html, "//data%.ad%.co%.kr/lit/j/[^']+/([0-9]+)%.pdf") ~= context["ukey"] then
      return false
    end
  elseif string.match(current_url, "^https://api%-adic%.ad%.co%.kr/api/v1/")
    or string.match(current_url .. "?", "%.json%?") then
    local json = cjson_safe.decode(html)
    if type(json) ~= "table" or json["error"] then
      return false
    end
    local info = json["pageInfo"]
    if string.match(current_url, "/lit/journal/getMonthList%.json%?") then
      local issue = string.match(item_value, "^[0-9]+:[0-9]+:(.+)$")
      if type(json["monthList"]) ~= "table" then
        return false
      end
      for _, row in ipairs(json["monthList"]) do
        if row["pissue"] == issue and type(row["ukey"]) == "number" then
          context["ukey"] = tostring(row["ukey"])
          break
        end
      end
      if not context["ukey"] then
        return false
      end
    elseif string.match(current_url, "/listComment%.json$") then
      local page = tonumber(string.match(http_stat["request_body"], "pageNumber=([0-9]+)"))
      if type(json["commentList"]) ~= "table"
        or type(info) ~= "table"
        or info["pageNumber"] ~= page
        or type(info["totalPages"]) ~= "number" then
        return false
      end
    elseif current_url == "https://api-adic.ad.co.kr/api/v1/ad/category/list"
      or string.match(current_url, "/ad/.+/list%.json$") then
      if type(json["adList"]) ~= "table" then
        return false
      end
    elseif current_url == "https://www.adic.or.kr/article/articleAd/listAds.json" then
      if type(json["resultList"]) ~= "table" then
        return false
      end
    elseif current_url == "https://www.adic.or.kr/article/articleAd/listArticles.json" then
      if type(json["articleList"]) ~= "table" then
        return false
      end
    elseif string.match(current_url, "^https://api%-adic%.ad%.co%.kr/api/v1/.+/info%?") then
      if json["ukey"] ~= tonumber(item_value) then
        return false
      end
      if string.match(current_url, "/journal/column/info%?") then
        if type(json["content"]) ~= "string"
          or not string.match(json["content"], "[^%s]") then
          return false
        end
      elseif string.match(current_url, "/lit/[a-z]+/info%?") then
        local file = json["contentFile"]
        if file ~= cjson_safe.null
          and (
            type(file) ~= "table"
            or type(file["name"]) ~= "string"
            or not string.match(file["name"], "[^%s]")
          ) then
          return false
        end
      end
    elseif string.match(current_url, "/list%.json%?ukey=") then
      local field = "article"
      if string.match(current_url, "/ad/all/list%.json%?") then
        field = "ad"
      end
      local list = json[field .. "List"]
      if type(list) ~= "table" then
        return false
      end
      local row = list[1]
      if #list == 0 and type(info) == "table" and info["totalCount"] == 0 then
        context["empty"] = true
      elseif type(row) ~= "table" or row["ukey"] ~= tonumber(item_value) then
        return false
      elseif field == "ad" then
        local ad_type = row["adType"]
        if not string.match(tostring(ad_type), "^[A-Z]$") then
          return false
        end
        if string.match(ad_type, "^[COPRTWX]$")
          and not string.match(tostring(row["oid"]), "^@[0-9]+|[0-9]+|[0-9]+$") then
          return false
        end
      elseif row["articleType"] ~= "JC" then
        return false
      end
    end
  elseif string.match(current_url, "^https://www%.adic%.or%.kr/") then
    if not string.match(html, "</[hH][tT][mM][lL]>") then
      return false
    end
    if string.match(current_url, "/lit/all/list%.do%?") then
      local results = string.match(html, "<div id=\"mainFramePanel1\">(.-)<div id=\"pagination\"")
      if not results then
        return false
      end
      local ukey = string.match(results, "href=\"/lit/[a-z]+/show%.do%?ukey=([0-9]+)[&\"]")
      if not ukey and string.match(html, "%.pagination%(0,") then
        context["empty"] = true
      elseif ukey ~= item_value then
        return false
      end
    elseif string.match(current_url, "/lit/journal/show%.") then
      if not string.match(html, "id=\"mainLeftFramePanel2%-1\">%s*[^<%s]") then
        return false
      end
    elseif string.match(current_url, "/ad/.+/show%.") then
      if string.match(html, "var currentAdUkey = '([0-9]+)'") ~= item_value then
        return false
      end
    elseif string.match(current_url, "/lit/[a-z]+/show%.")
      or string.match(current_url, "/journal/column/") then
      if string.match(html, "id=\"queryString\" value='ukey=([0-9]+)") ~= item_value then
        return false
      end
      if string.match(current_url, "/journal/column/index%.ojsp%?")
        and not string.match(html, "href=\"show%.do%?ukey=[0-9]+\"") then
        return false
      end
    end
  end

  retry_url = false
  tries = 0
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  status_code = http_stat["statcode"]
  set_item(url["url"])

  if not logged_response then
    url_count = url_count + 1
    io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
    io.stdout:flush()
    retry_url = true
  end
  logged_response = false

  if killgrab then
    return wget.actions.ABORT
  end

  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    abort_item()
    return wget.actions.EXIT
  end

  local newloc = nil
  if status_code >= 300 and status_code <= 399 then
    if http_stat["newloc"] then
      newloc = urlparse.absolute(url["url"], http_stat["newloc"])
    end
  end

  if status_code == 0 or http_stat["res"] < 0 or retry_url then
    io.stdout:write("Server returned bad response. ")
    io.stdout:flush()
    tries = tries + 1
    local maxtries = 5
    if tries > maxtries then
      io.stdout:write(" Skipping.\n")
      io.stdout:flush()
      tries = 0
      abort_item()
      return wget.actions.EXIT
    end
    local sleep_time = math.random(
      math.floor(math.pow(2, tries-0.5)),
      math.floor(math.pow(2, tries))
    )
    io.stdout:write("Sleeping " .. sleep_time .. " seconds.\n")
    io.stdout:flush()
    os.execute("sleep " .. sleep_time)
    return wget.actions.CONTINUE
  else
    downloaded[url["url"]] = true
  end

  if newloc then
    if processed(newloc) or not allowed(newloc, url["url"]) then
      tries = 0
      return wget.actions.EXIT
    end
  end

  tries = 0

  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_download_time)
  local function submit_backfeed(items, key)
    local tries = 0
    local maxtries = 5
    while tries < maxtries do
      if killgrab then
        return false
      end
      local body, code, headers, status = https.request(
        "https://legacy-api.arpa.li/backfeed/legacy/" .. key,
        items .. "\0"
      )
      if code == 200 and body ~= nil and cjson.decode(body)["status_code"] == 200 then
        io.stdout:write(string.match(body, "^(.-)%s*$") .. "\n")
        io.stdout:flush()
        return nil
      end
      io.stdout:write("Failed to submit discovered URLs." .. tostring(code) .. tostring(body) .. "\n")
      io.stdout:flush()
      os.execute("sleep " .. math.floor(math.pow(2, tries)))
      tries = tries + 1
    end
    kill_grab()
    error()
  end

  local file = io.open(item_dir .. "/" .. warc_file_base .. "_bad-items.txt", "w")
  for url, _ in pairs(bad_items) do
    file:write(url .. "\n")
  end
  file:close()
  for key, data in pairs({
    ["adic-hvcv2vkavwjlg9ek"] = discovered_items,
    ["adic-media-fpkrrvg2f67d06d5"] = discovered_media,
    ["urls-4k45q4wlu1flxi8i"] = discovered_outlinks
  }) do
    print("queuing for", string.match(key, "^(.+)%-"))
    local items = nil
    local count = 0
    for item, _ in pairs(data) do
      print("found item", item)
      if items == nil then
        items = item
      else
        items = items .. "\0" .. item
      end
      count = count + 1
      if count == 1000 then
        submit_backfeed(items, key)
        items = nil
        count = 0
      end
    end
    if items ~= nil then
      submit_backfeed(items, key)
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  if abortgrab then
    abort_item()
  end
  return exit_status
end
