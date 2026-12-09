# frozen_string_literal: true

require "net/http"
require "uri"
require "json"

require_relative "errors"
require_relative "parsed_page"
require_relative "plugins"
require_relative "skyscanner"
require_relative "southwest"
require_relative "version"

module ScrapeUnblocker
  # Client for the ScrapeUnblocker API.
  #
  #   su = ScrapeUnblocker::Client.new(api_key: "YOUR_API_KEY")
  #   html = su.get_page_source("https://example.com")
  class Client
    include Plugins

    DEFAULT_BASE_URL = "https://api.scrapeunblocker.com"
    API_KEY_HEADER = "x-scrapeunblocker-key"
    RETRYABLE = [429, 502, 503, 504].freeze

    # @return [Skyscanner] the Skyscanner plugin endpoints
    attr_reader :skyscanner

    # @return [Southwest] the Southwest Airlines plugin endpoints
    attr_reader :southwest

    def initialize(api_key: nil, base_url: DEFAULT_BASE_URL, timeout: 180, max_retries: 2, transport: nil)
      @api_key = api_key || ENV["SCRAPEUNBLOCKER_KEY"]
      if @api_key.nil? || @api_key.empty?
        raise Error, "No API key provided. Pass api_key: or set the " \
                     "SCRAPEUNBLOCKER_KEY environment variable. Get your key " \
                     "at https://app.scrapeunblocker.com"
      end
      @base_url = base_url.sub(%r{/+\z}, "")
      @timeout = timeout
      @max_retries = max_retries
      @transport = transport || method(:net_http_transport)
      @skyscanner = Skyscanner.new(self)
      @southwest = Southwest.new(self)
    end

    # Fetch a URL and return the fully rendered HTML.
    #
    # +steps+ is an ordered Array of browser-action Hashes the API runs in the
    # real browser after the page loads (each Hash carries an +action+ and its
    # fields): +wait_for+ {selector, selector_type?, timeout_ms?}, +wait_for_text+
    # {value, timeout_ms?}, +wait+ {value}, +click+ {selector, selector_type?,
    # timeout_ms?}, +type+ {selector, selector_type?, value, clear?, timeout_ms?},
    # +select+ {selector, selector_type?, value, timeout_ms?}, +press_key+ {value},
    # +scroll+ {value}. +selector_type+ is one of "css" (default), "xPath",
    # "className" or "tagName". The steps run once and are not idempotent; if a
    # step fails the API answers HTTP 422 with a JSON body naming the failed step,
    # which surfaces here as a ScrapeUnblocker::ValidationError.
    #
    # +list_elements+, when true, makes the API return a JSON summary of the
    # matched elements ({"url", "count", "elements"}) instead of HTML. This method
    # then returns that parsed Hash rather than an HTML String.
    #
    # +session+ is a sticky session id (1-64 letters, digits, "_", "." or "-"):
    # calls with the same id leave through the same proxy IP (see the README's
    # "Sticky sessions"). The String this returns carries no response headers,
    # so it cannot say whether the session's IP changed; when you need to know,
    # use a method that returns a result object (#get_page_with_headers,
    # #get_page_with_cookies, #get_parsed, #get_page_with_xhr, #screenshot) and
    # read its #session_changed.
    #
    # When the target page itself answers 404 or 410 this raises
    # ScrapeUnblocker::TargetNotFoundError (billed; the not-found page is on #html).
    def get_page_source(url, proxy_country: nil, time_sleep: nil, method: nil, value: nil, method_timeout: nil,
                        steps: nil, list_elements: nil, session: nil)
      body = request("/getPageSource",
                     url: url, proxy_country: proxy_country, time_sleep: time_sleep,
                     method: method, value: value, method_timeout: method_timeout,
                     steps: (steps ? JSON.generate(steps) : nil),
                     list_elements: (list_elements ? true : nil),
                     session: session)[:body]
      return JSON.parse(body) if list_elements

      body
    end

    # Fetch a URL and return the rendered page as clean Markdown (a UTF-8 String).
    #
    # Built for LLMs, agents and RAG pipelines. The page is rendered in a real
    # browser behind the same anti-bot bypass chain as #get_page_source, then
    # converted to Markdown: headings, lists, tables, absolute links, images with
    # their alt text and code blocks, without scripts, styles, navigation,
    # footers, forms or hidden elements. Billed like an HTML call.
    #
    # +main_content_only+ (default true) keeps only the page's main content,
    # without navigation, the site header, footer and sidebars; pass false to
    # convert the whole page. +proxy_country+, +time_sleep+, +method+, +value+,
    # +method_timeout+, +steps+ and +session+ work as in #get_page_source (the
    # returned String cannot say whether the session's IP changed either).
    #
    # When the target page itself answers 404 or 410 this raises
    # ScrapeUnblocker::TargetNotFoundError (billed; the not-found page, as
    # Markdown, is on #html).
    def get_markdown(url, main_content_only: true, proxy_country: nil, time_sleep: nil, method: nil, value: nil,
                     method_timeout: nil, steps: nil, session: nil)
      body = request("/getPageSource",
                     url: url, markdown: true,
                     main_content_only: (main_content_only == false ? false : nil),
                     proxy_country: proxy_country, time_sleep: time_sleep,
                     method: method, value: value, method_timeout: method_timeout,
                     steps: (steps ? JSON.generate(steps) : nil),
                     session: session)[:body]
      # The API always sends Markdown as UTF-8; Net::HTTP hands the body over
      # as binary, which breaks string operations on non-ASCII text.
      body.dup.force_encoding(Encoding::UTF_8)
    end

    # Fetch a URL and return structured JSON instead of HTML.
    #
    # A page that rendered but held no structured data comes back as a
    # ParsedPage with #data_extracted? false and the rendered page on #html
    # (billed like any delivered page). Raises
    # ScrapeUnblocker::TargetNotFoundError (billed, #html nil) when the target
    # page itself answered 404 or 410.
    #
    # +session+ works as in #get_page_source; ParsedPage#session_changed says
    # whether the session's IP changed on this call.
    def get_parsed(url, proxy_country: nil, time_sleep: nil, refresh_rules: false, rules_hint: nil, session: nil)
      response = request("/getPageSource",
                         url: url, parsed_data: true, proxy_country: proxy_country,
                         time_sleep: time_sleep,
                         refresh_rules: (refresh_rules ? true : nil),
                         rules_hint: rules_hint, session: session)
      ParsedPage.from_hash(JSON.parse(response[:body]), session_changed: response[:session_changed])
    end

    # Fetch a URL and also return the cookies and proxy that served it.
    #
    # +session+ works as in #get_page_source; PageResult#session_changed says
    # whether the session's IP changed on this call.
    def get_page_with_cookies(url, proxy_country: nil, time_sleep: nil, session: nil)
      response = request("/getPageSource",
                         url: url, get_cookies: true, proxy_country: proxy_country,
                         time_sleep: time_sleep, session: session)
      PageResult.from_hash(JSON.parse(response[:body]), session_changed: response[:session_changed])
    end

    # Fetch a URL and also return the target's status code, the final URL and
    # the response headers that served it.
    #
    # Returns a PageWithHeaders: +html+, +status_code+ (the target's own
    # status), +final_url+ (after redirects), +headers+ (the target's response
    # headers with lowercase names; a header sent more than once is joined with
    # ", " except "set-cookie", which is always an Array of Strings),
    # +request_headers+ (the headers sent to the target) and +proxy+ (the
    # exit's lowercase ISO-2 country). Each of them is nil when the render path
    # could not observe it. +get_cookies+ also returns the cookies, as
    # #get_page_with_cookies does; +cookies+ is nil without it. +session+
    # works as in #get_page_source, and +session_changed+ says whether the
    # session's IP changed on this call.
    #
    # A target page that answers 401, 451 or 5xx is returned, with the target's
    # status on +status_code+. When the target page itself answers 404 or 410
    # this raises ScrapeUnblocker::TargetNotFoundError (billed; the not-found
    # page is on #html and the full JSON, headers included, on #body).
    def get_page_with_headers(url, get_cookies: false, proxy_country: nil, time_sleep: nil, session: nil)
      response = request("/getPageSource",
                         url: url, get_headers: true, get_cookies: (get_cookies ? true : nil),
                         proxy_country: proxy_country, time_sleep: time_sleep, session: session)
      PageWithHeaders.from_hash(JSON.parse(response[:body]), session_changed: response[:session_changed])
    end

    # Fetch a URL and return the page's own XHR/fetch responses with it.
    #
    # Many sites render from a JSON API the page calls itself, and that API
    # often refuses direct requests (the page signs each call). The page is
    # rendered in a real browser and every XHR/fetch response whose URL
    # contains +capture_xhr+ (e.g. "/api/search") comes back in the order the
    # page received it: up to 20 responses and 10 MB of bodies. +steps+ (same
    # format as #get_page_source) make the page fire the call. Returns a
    # CapturedPage; a failed step raises ScrapeUnblocker::ValidationError whose
    # body holds the step_failed JSON, including "xhr". +session+ works as in
    # #get_page_source; CapturedPage#session_changed says whether the session's
    # IP changed on this call.
    def get_page_with_xhr(url, capture_xhr, steps: nil, proxy_country: nil, session: nil)
      response = request("/getPageSource",
                         url: url, capture_xhr: capture_xhr, proxy_country: proxy_country,
                         steps: (steps ? JSON.generate(steps) : nil), session: session)
      CapturedPage.from_hash(JSON.parse(response[:body]), session_changed: response[:session_changed])
    end

    SCREENSHOT_FORMATS = { "png" => "png", "jpeg" => "jpeg", "jpg" => "jpeg" }.freeze
    private_constant :SCREENSHOT_FORMATS

    # Render a URL in a real browser and return an image of the page.
    #
    # The page is loaded behind the same anti-bot bypass chain as
    # #get_page_source and captured as a PNG or JPEG. +full_page+ false
    # (default) captures the visible window; true captures the whole page, cut
    # at 16,000 px (Screenshot#clipped? is then true). +format+ is "png"
    # (default) or "jpeg" ("jpg" is accepted too); anything else raises
    # ArgumentError before a request is sent. A PNG over 10 MB comes back as a
    # JPEG; Screenshot#format says which one you got. +steps+ (same format as
    # #get_page_source) run before the capture, e.g. to accept a cookie banner;
    # +proxy_country+ and +session+ work as in #get_page_source, and
    # Screenshot#session_changed says whether the session's IP changed.
    #
    # Returns a Screenshot: +content+ (the image bytes), +content_type+,
    # +format+, +width+, +height+, +clipped?+, +origin_status+ and
    # +session_changed?+, plus +save(path)+.
    #
    # When the target page itself answers 404 or 410 this raises
    # ScrapeUnblocker::TargetNotFoundError (billed; the image of the not-found
    # page is on #screenshot). A block raises BlockedError (403, not billed);
    # bad parameters or a failed step raise ValidationError (422); a page that
    # loaded but could not be captured raises ServerError (502, not billed).
    # The API caps a screenshot call at 90 seconds; the client's default
    # +timeout+ (180) leaves room for that, so keep it at 120 or more if you
    # lower it.
    def screenshot(url, full_page: false, format: "png", proxy_country: nil, steps: nil, session: nil)
      image_format = SCREENSHOT_FORMATS[format.to_s.strip.downcase]
      raise ArgumentError, "format must be \"png\" or \"jpeg\", not #{format.inspect}" if image_format.nil?

      response = request("/getPageSource",
                         url: url, screenshot: true,
                         screenshot_full_page: (full_page ? true : nil),
                         # PNG is the API's default, so it is only sent for JPEG.
                         screenshot_format: (image_format == "png" ? nil : image_format),
                         proxy_country: proxy_country,
                         steps: (steps ? JSON.generate(steps) : nil), session: session)
      content_type = response[:headers]["content-type"].to_s
      unless content_type.strip.downcase.start_with?("image/")
        # A host that does not know screenshot=true answers with the page's HTML.
        raise APIError.new("Expected an image from a screenshot call, but the API answered with " \
                           "#{content_type.empty? ? 'no Content-Type' : content_type}.",
                           status_code: response[:status], body: response[:body])
      end

      Screenshot.from_response(response[:body], response[:headers])
    end

    # Run a Google search and return the parsed SERP as a Hash: "organic"
    # results and "topAds" / "bottomAds" (title, real url, description,
    # position, displayedUrl, domain, favicon, sitelinks; organic adds source,
    # date, rating, richSnippet and thumbnail, ads advertiser), "aiOverview",
    # "totalResults", the "proxyCountry" and "language" actually used, and the
    # first page's other blocks: peopleAlsoAsk, relatedSearches,
    # relatedSearchLinks, knowledgeGraph, topStories, videos (title, url,
    # platform, channel, date, duration, views), shortVideos (title, url,
    # platform, channel, duration), images (title, url of the page, source,
    # imageUrl), discussions (social posts and forum threads: title, url,
    # platform, author, date, publishedAt, engagement, duration),
    # localResults, relatedWebsites (title, url, domain, source, ...), hotels
    # (name, price, priceRaw, currency, rating, ratingMax, reviews, stars,
    # source, url, ...), shoppingResults, sponsoredProducts (shopping ads: the
    # shoppingResults fields plus domain; url is nil because an ad links
    # through Google's click tracker) and spellingCorrection (each empty or
    # nil when Google shows none). Every block is read the same way whatever
    # +language+ the page is in.
    # +captcha_pause+ is kept for compatibility; the API ignores it.
    #
    # +full_urls+ waits until Google gives out every result's real URL.
    # Google releases a results page's links a few at a time, the last ones
    # up to about 40 seconds after the search. Without it the call returns
    # sooner, and a result whose link has not come yet has the site's home
    # page as its "url" (or a Google redirect link when Google shows no
    # site). With it, the call takes up to about 40 seconds longer, and the
    # links of the page's video, short video, discussion and related-website
    # cards are followed to the real page as well. Billed the same.
    #
    # +language+ is the language of the Google interface, as a language
    # code: "de", "fr", "pt-BR", "zh-TW" (Google's hl). English when omitted.
    # It is more than the labels: Google ranks by it too, so language: "de"
    # with proxy_country: "DE" returns what a German user sees (German
    # Wikipedia, the brand's German accounts). The response's "language"
    # says which language was used. A value that is not a language code
    # raises ScrapeUnblocker::ValidationError (422).
    def serp(keyword, proxy_country: nil, pages_to_check: 1, wait_after_load: 0, captcha_pause: 0,
             full_urls: false, language: nil)
      post_json("/serpApi",
                keyword: keyword, proxy_country: proxy_country,
                pages_to_check: pages_to_check,
                wait_after_load: (wait_after_load.zero? ? nil : wait_after_load),
                captcha_pause: (captcha_pause.zero? ? nil : captcha_pause),
                full_urls: (full_urls ? true : nil),
                language: language)
    end

    # Search Google Local (Maps) and return the businesses as a Hash.
    #
    # Returns businesses (~20 per page), each with name, rating, reviews,
    # price, category, address, hours and a top review snippet. Local results
    # are location-sensitive, so set +proxy_country+ (and optionally +gl+).
    # +pages+ (1-10, default 1) fetches more result pages, merged into one
    # +results+ list without repeats; each page that returned new businesses
    # is billed as one request, see +pagesFetched+. A search can run out of
    # results before +pages+.
    def google_local(keyword, proxy_country: nil, hl: nil, gl: nil, pages: nil)
      post_json("/maps/google-local",
                keyword: keyword, proxy_country: proxy_country, hl: hl, gl: gl, pages: pages)
    end

    # Search Google Images and return the image results as a Hash.
    #
    # Returns image results, each with the full-size +imageUrl+ and its
    # +sourceDomain+, plus the source page URL, title, source name, thumbnail
    # URL, pixel dimensions and file size. +q+ is the search keyword. Set
    # +proxy_country+ to target a market (the Google market follows it; +gl+
    # is an optional override), +pages+ (1-5, ~100 results each; each page
    # fetched is billed as one request, see +pagesFetched+) and +max_results+
    # (1-500) to cap the count. +time_range+ ("hour", "day", "week", "month",
    # "year") keeps only the images Google found in that recent period, e.g.
    # the new ones since the last scheduled scan; +date_from+ / +date_to+
    # ("YYYY-MM-DD", each optional) set a fixed window instead. The two forms
    # cannot be combined.
    def google_images(q, proxy_country: nil, pages: nil, gl: nil, max_results: nil,
                      time_range: nil, date_from: nil, date_to: nil)
      post_json("/images/google-search",
                q: q, pages: pages, gl: gl, max_results: max_results, proxy_country: proxy_country,
                time_range: time_range, date_from: date_from, date_to: date_to)
    end

    # Fetch an advertiser's Meta (Facebook) Ad Library ads and return them as a Hash.
    #
    # +advertiser+ is the advertiser name or page to look up. Optional filters:
    # +country+ (the Ad Library region), +active_status+ (active or inactive
    # ads), +media_type+ (image, video, etc.) and +max_ads+ (a cap on how many
    # ads to return). Unset filters are dropped from the request and the API
    # applies its own defaults.
    def meta_ad_library(advertiser, country: nil, active_status: nil, media_type: nil, max_ads: nil)
      post_json("/ads/meta-ad-library",
                advertiser: advertiser, country: country, active_status: active_status,
                media_type: media_type, max_ads: max_ads)
    end

    # Search Oopbuy (1688, Taobao or official channel) and return the goods as a Hash.
    #
    # Returns matched products, each with spu, channel, title, titleCn, price,
    # originalPrice, priceCny, monthSold, image and url. +channel+ is one of
    # "1688" (default), "taobao" or "official"; +sort+ is one of "default",
    # "price_asc", "price_desc" or "best_selling". +page_size+ max is 60.
    # A brand keyword returns 200 with keywordRejected = true and no products.
    def oopbuy_search(keyword, channel: "1688", page: 1, page_size: 20, sort: "default", proxy_country: nil)
      post_json("/goods/oopbuy-search",
                keyword: keyword, channel: channel, page: page,
                page_size: page_size, sort: sort, proxy_country: proxy_country)
    end

    # Search eBay and return the listings as a Hash.
    #
    # Each listing carries title, numeric price and currency, condition (with a
    # normalised conditionCode), seller username and feedback, shipping cost,
    # sold/watcher/bid counts, image and a clean item URL.
    #
    # +marketplace+ is a regional eBay host such as "ebay.com" (default) or
    # "ebay.de"; +condition+ is one of "new", "open_box", "refurbished", "used"
    # or "for_parts"; +sort+ is one of "best_match" (default), "newly_listed",
    # "ending_soon", "price_asc" or "price_desc"; +listing_type+ is "all"
    # (default), "buy_it_now" or "auction"; +page_size+ is 60, 120 or 240.
    #
    # When eBay finds no exact match it still serves a page of loosely related
    # suggestions, and the response then carries <tt>exactMatches: false</tt>.
    def ebay_search(keyword, marketplace: "ebay.com", page: 1, page_size: 60,
                    condition: nil, sort: "best_match", listing_type: "all",
                    min_price: nil, max_price: nil, free_shipping: false,
                    seller: nil, category: nil, proxy_country: nil)
      post_json("/marketplace/ebay-search",
                keyword: keyword, marketplace: marketplace, page: page,
                page_size: page_size, condition: condition, sort: sort,
                listing_type: listing_type, min_price: min_price,
                max_price: max_price,
                free_shipping: free_shipping ? true : nil,
                seller: seller, category: category,
                proxy_country: proxy_country)
    end

    # Scrape one Amazon product by ASIN or URL and return it as a Hash.
    #
    # Returns title, brand, numeric price and currency, list price and savings,
    # availability, rating, review count, seller, feature bullets, categories
    # and images. Prices come back in the marketplace's own currency:
    # +proxy_country+ defaults to the marketplace's home country
    # (amazon.com -> US). Pass either
    # +asin+ (with +marketplace+) or a full product +url+.
    def amazon_product(asin: nil, url: nil, marketplace: "amazon.com", proxy_country: nil)
      post_json("/marketplace/amazon-product",
                asin: asin, url: url, marketplace: marketplace,
                proxy_country: proxy_country)
    end

    # Search Amazon and return the result cards as an Array of Hashes.
    #
    # Each card carries asin, title, numeric price and currency, list price,
    # rating, review count, a clean product URL, image and the sponsored /
    # prime flags. +sort+ is "featured" (default), "price_asc", "price_desc",
    # "avg_review" or "newest". Prices are in the marketplace's own currency;
    # +proxy_country+ defaults to the marketplace's home country.
    def amazon_search(keyword, marketplace: "amazon.com", page: 1, sort: "featured",
                      min_price: nil, max_price: nil, proxy_country: nil)
      post_json("/marketplace/amazon-search",
                keyword: keyword, marketplace: marketplace, page: page,
                sort: sort, min_price: min_price, max_price: max_price,
                proxy_country: proxy_country)
    end

    # Fetch an image and return its bytes exactly as the image host serves them -
    # the original format (JPEG, PNG, WebP, AVIF, GIF, SVG, ...), nothing
    # re-encoded. +url+ must point at the image itself: a page URL raises
    # UnsupportedContentError, and an image the host answers 404 or 410 for
    # raises TargetNotFoundError.
    def get_image(url, proxy_country: nil)
      request("/getImage", url: url, proxy_country: proxy_country)[:body]
    end

    # @api private
    # Scrape a public TikTok creator profile and its newest videos.
    #
    # Returns the exact follower, following, like and video counts, bio, bio
    # link, verified / private / organization / seller flags, avatar and a
    # +videos+ array of the creator's newest posts (up to 200), each in the
    # full #tiktok_video shape. No login.
    def tiktok_profile(username, max_videos: 10, video_details: true, proxy_country: nil)
      post_json("/social/tiktok-profile",
                username: username, max_videos: max_videos,
                video_details: video_details ? nil : false,
                proxy_country: proxy_country)
    end

    # Scrape one TikTok video or photo post: exact plays, likes, comments,
    # shares, saves and reposts, hashtags, mentions, author, music, play /
    # download URLs, subtitle tracks and, with +include_transcript+, the
    # transcript as text.
    def tiktok_video(url, include_transcript: false, transcript_language: nil, proxy_country: nil)
      post_json("/social/tiktok-video",
                url: url, include_transcript: include_transcript ? true : nil,
                transcript_language: transcript_language, proxy_country: proxy_country)
    end

    # Scrape a TikTok hashtag: total views and videos plus its videos (up to 200).
    def tiktok_hashtag(hashtag, max_videos: 10, video_details: true, proxy_country: nil)
      post_json("/social/tiktok-hashtag",
                hashtag: hashtag, max_videos: max_videos,
                video_details: video_details ? nil : false,
                proxy_country: proxy_country)
    end

    # Search TikTok videos by keyword. Runs in a browser session that clears
    # TikTok's captcha, so +results+ carry TikTok's own ranking (region via
    # +proxy_country+), each in the full #tiktok_video shape. 20-45 s.
    def tiktok_search(query, max_results: 20, proxy_country: nil)
      post_json("/social/tiktok-search",
                query: query, max_results: max_results, proxy_country: proxy_country)
    end

    # Scrape the comments of a TikTok post (text, date, likes, reply count,
    # author, creator flags, preloaded replies) plus +totalComments+ and
    # +hasMore+. Runs in a browser session that clears TikTok's captcha. 20-45 s.
    def tiktok_comments(url, max_comments: 50, proxy_country: nil)
      post_json("/social/tiktok-comments",
                url: url, max_comments: max_comments, proxy_country: proxy_country)
    end

    # Search Temu by keyword. Returns the matching product urls (about 40 per
    # page); fetch each url's data with #temu_product.
    #
    # @deprecated Temu's plugin is unlisted; kept for compatibility.
    # @param keyword [String] Search phrase, e.g. 'kids toys' or 'phone case'.
    # @param limit [Integer] Max product urls to return (one search page carries ~40). API
    # default: 40.
    # @param sort [String] Result order, using Temu's own sort: `relevance` (default),
    # `best_selling`, `recent`, `price_asc` or `price_desc`.
    # Calls POST /goods/temu-search.
    def temu_search(keyword, limit: nil, sort: nil)
      post_json("/goods/temu-search", {
        keyword: keyword,
        limit: limit,
        sort: sort,
      })
    end

    # Scrape a Temu product page.
    #
    # @deprecated Temu's plugin is unlisted; kept for compatibility.
    # @param url [String] Full Temu product url, e.g.
    # 'https://www.temu.com/xyz-g-601099512345678.html'. Must be a product page (its path ends
    # in `-g-<id>.html`).
    # Calls POST /goods/temu-product.
    def temu_product(url)
      post_json("/goods/temu-product", {
        url: url,
      })
    end

    def post_json(path, params)
      JSON.parse(request(path, params)[:body])
    end

    private

    def request(path, params)
      url = "#{@base_url}#{path}?#{build_query(params)}"
      headers = {
        API_KEY_HEADER => @api_key,
        "User-Agent" => "scrapeunblocker-ruby/#{VERSION}",
        "Accept" => "*/*"
      }

      attempt = 0
      loop do
        result = @transport.call(url, headers)
        status = result[:status].to_i
        body = result[:body].to_s

        if RETRYABLE.include?(status) && attempt < @max_retries
          sleep([0.5 * (2**attempt), 8.0].min)
          attempt += 1
          next
        end

        response_headers = (result[:headers] || {}).to_h { |k, v| [k.to_s.downcase, Array(v).join(", ")] }
        if status >= 200 && status < 300
          # A sticky session call answered through another IP than the session's.
          session_changed = response_headers["x-session-changed"].to_s.strip == "true"
          return { status: status, body: body, session_changed: session_changed, headers: response_headers }
        end

        raise ScrapeUnblocker.error_for_status(status, body, response_headers,
                                               screenshot: params[:screenshot] == true)
      end
    end

    def build_query(params)
      params.each_with_object([]) do |(key, value), acc|
        next if value.nil?

        # A list is a repeated parameter (stars=4&stars=5), as the API reads it.
        Array(value).each do |item|
          item = item ? "true" : "false" if item == true || item == false
          acc << "#{key}=#{URI.encode_www_form_component(item.to_s)}"
        end
      end.join("&")
    end

    def net_http_transport(url, headers)
      uri = URI.parse(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 30
      http.read_timeout = @timeout

      request = Net::HTTP::Post.new(uri.request_uri)
      headers.each { |k, v| request[k] = v }

      begin
        response = http.request(request)
      rescue Net::OpenTimeout, Net::ReadTimeout => e
        raise TimeoutError, "Request timed out after #{@timeout}s: #{e.message}"
      rescue StandardError => e
        raise ConnectionError, "Could not reach the API: #{e.message}"
      end

      { status: response.code.to_i, body: response.body, headers: response.each_header.to_h }
    end
  end
end
