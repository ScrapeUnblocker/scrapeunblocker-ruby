# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "scrapeunblocker"

class ClientTest < Minitest::Test
  def make_client(queue, **options)
    @urls = []
    @last_headers = {}
    transport = lambda do |url, headers|
      @urls << url
      @last_headers = headers
      queue.shift
    end
    ScrapeUnblocker::Client.new(api_key: "test-key", transport: transport, **options)
  end

  def test_raises_without_api_key
    ENV.delete("SCRAPEUNBLOCKER_KEY")
    assert_raises(ScrapeUnblocker::Error) { ScrapeUnblocker::Client.new }
  end

  def test_reads_api_key_from_env
    ENV["SCRAPEUNBLOCKER_KEY"] = "from-env"
    client = ScrapeUnblocker::Client.new(transport: ->(_u, _h) { { status: 200, body: "ok" } })
    assert_equal "ok", client.get_page_source("https://example.com")
  ensure
    ENV.delete("SCRAPEUNBLOCKER_KEY")
  end

  def test_get_page_source_returns_html
    client = make_client([{ status: 200, body: "<html>hi</html>" }])
    html = client.get_page_source("https://example.com", proxy_country: "US")

    assert_equal "<html>hi</html>", html
    assert_includes @urls[0], "/getPageSource"
    assert_includes @urls[0], "proxy_country=US"
    assert_equal "test-key", @last_headers["x-scrapeunblocker-key"]
  end

  def test_omits_nil_params
    client = make_client([{ status: 200, body: "ok" }])
    client.get_page_source("https://example.com")
    refute_includes @urls[0], "proxy_country"
    refute_includes @urls[0], "time_sleep"
  end

  def test_get_page_source_encodes_steps_as_json_query_param
    client = make_client([{ status: 200, body: "<html>done</html>" }])
    steps = [
      { "action" => "wait_for", "selector" => "#results" },
      { "action" => "type", "selector" => "input#q", "value" => "hello", "clear" => true },
      { "action" => "press_key", "value" => "Enter" }
    ]
    html = client.get_page_source("https://example.com", steps: steps)

    assert_equal "<html>done</html>", html
    query = URI.parse(@urls[0]).query
    steps_param = URI.decode_www_form(query).to_h["steps"]
    assert_equal steps, JSON.parse(steps_param)
  end

  def test_get_page_source_omits_steps_when_absent
    client = make_client([{ status: 200, body: "ok" }])
    client.get_page_source("https://example.com")
    refute_includes @urls[0], "steps="
    refute_includes @urls[0], "list_elements"
  end

  def test_get_page_source_list_elements_returns_parsed_json
    payload = { "url" => "https://example.com", "count" => 2,
                "elements" => [{ "text" => "a" }, { "text" => "b" }] }
    client = make_client([{ status: 200, body: JSON.generate(payload) }])
    out = client.get_page_source("https://example.com", list_elements: true)

    assert_equal payload, out
    assert_includes @urls[0], "list_elements=true"
  end

  def test_get_page_source_surfaces_step_failed_422
    body = JSON.generate("error" => "step_failed", "step_index" => 0,
                         "action" => "wait_for", "reason" => "timeout",
                         "selector" => "#missing", "html" => "<html></html>")
    client = make_client([{ status: 422, body: body }], max_retries: 0)
    err = assert_raises(ScrapeUnblocker::ValidationError) do
      client.get_page_source("https://example.com",
                             steps: [{ "action" => "wait_for", "selector" => "#missing" }])
    end
    assert_equal 422, err.status_code
    assert_equal body, err.body
  end

  MARKDOWN = "# A Light in the Attic\n\n| Price | £51.77 |\n| --- | --- |\n"

  def markdown_query(url)
    URI.decode_www_form(URI.parse(url).query).to_h
  end

  def test_get_markdown_sends_markdown_and_returns_the_text
    # Net::HTTP hands the body over as binary; the client returns it as UTF-8.
    client = make_client([{ status: 200, body: MARKDOWN.b,
                            headers: { "content-type" => "text/markdown; charset=utf-8" } }])
    out = client.get_markdown("https://example.com/book", proxy_country: "US")

    assert_equal MARKDOWN, out
    assert_equal Encoding::UTF_8, out.encoding
    assert_equal "/getPageSource", URI.parse(@urls[0]).path
    query = markdown_query(@urls[0])
    assert_equal "https://example.com/book", query["url"]
    assert_equal "true", query["markdown"]
    assert_equal "US", query["proxy_country"]
    # The API keeps only the main content by default, so true is never sent.
    refute query.key?("main_content_only")
    # The other response formats cannot be combined with markdown.
    %w[parsed_data get_cookies list_elements].each { |other| refute query.key?(other) }
    assert_equal "test-key", @last_headers["x-scrapeunblocker-key"]
  end

  def test_get_markdown_sends_main_content_only_false_only_when_false
    client = make_client(Array.new(3) { { status: 200, body: "# x" } })
    client.get_markdown("https://example.com", main_content_only: false)
    client.get_markdown("https://example.com", main_content_only: true)
    client.get_markdown("https://example.com", main_content_only: nil)
    first, second, third = @urls.map { |url| markdown_query(url) }

    assert_equal "true", first["markdown"]
    assert_equal "false", first["main_content_only"]
    refute second.key?("main_content_only")
    refute third.key?("main_content_only")
  end

  def test_get_markdown_passes_render_options_and_steps
    client = make_client([{ status: 200, body: "# x" }])
    steps = [{ "action" => "click", "selector" => "#more" }]
    client.get_markdown("https://example.com", time_sleep: 2, method: "css", value: ".content",
                                               method_timeout: 10, steps: steps)
    query = markdown_query(@urls[0])

    assert_equal "2", query["time_sleep"]
    assert_equal "css", query["method"]
    assert_equal ".content", query["value"]
    assert_equal "10", query["method_timeout"]
    assert_equal steps, JSON.parse(query["steps"])
  end

  def test_get_markdown_target_not_found_carries_the_markdown_page
    client = make_client([{ status: 404, body: "# Not Found", headers: { "X-Origin-Status" => "404" } }])
    err = assert_raises(ScrapeUnblocker::TargetNotFoundError) { client.get_markdown("https://example.com/gone") }

    assert_equal 404, err.origin_status
    assert_equal "# Not Found", err.html
    assert_equal 1, @urls.length
  end

  def test_get_parsed_returns_parsed_page
    payload = { "data" => { "page_type" => "product", "source" => "schema.org", "data" => { "price" => 10 } } }
    client = make_client([{ status: 200, body: JSON.generate(payload) }])
    result = client.get_parsed("https://example.com/p/1", refresh_rules: true, rules_hint: "price missing")

    assert_instance_of ScrapeUnblocker::ParsedPage, result
    assert_equal "product", result.page_type
    assert_equal({ "price" => 10 }, result.data)
    assert result.data_extracted?
    assert_nil result.html
    assert_nil result.detail
    assert_includes @urls[0], "parsed_data=true"
    assert_includes @urls[0], "refresh_rules=true"
  end

  def test_get_parsed_with_no_data_returns_the_page
    payload = {
      "data" => { "page_type" => "unknown", "data" => {} },
      "data_extracted" => false,
      "detail" => "The page was rendered, but no structured data could be extracted from it. " \
                  "The rendered HTML is in `html`.",
      "html" => "<html>\n <body>\n  <h1>\n   Example\n  </h1>\n </body>\n</html>"
    }
    client = make_client([{ status: 200, body: JSON.generate(payload) }])
    result = client.get_parsed("https://example.com")

    assert_instance_of ScrapeUnblocker::ParsedPage, result
    refute result.data_extracted?
    assert_equal "unknown", result.page_type
    assert_equal({}, result.data)
    assert_includes result.html, "Example"
    assert result.detail.start_with?("The page was rendered")
    assert_equal 1, @urls.size
  end

  def test_serp_targets_serpapi
    client = make_client([{ status: 200, body: JSON.generate("organic" => []) }])
    out = client.serp("hello world", pages_to_check: 2)

    assert_equal({ "organic" => [] }, out)
    assert_includes @urls[0], "/serpApi"
    assert_includes @urls[0], "pages_to_check=2"
    refute_includes @urls[0], "full_urls"
    refute_includes @urls[0], "language"
  end

  def test_serp_sends_language_only_when_set
    client = make_client([{ status: 200, body: JSON.generate("organic" => [], "language" => "de") },
                          { status: 200, body: JSON.generate("organic" => []) }])
    out = client.serp("hello world", proxy_country: "DE", language: "de")
    client.serp("hello world")

    assert_equal "de", out["language"]
    first = URI.decode_www_form(URI.parse(@urls[0]).query).to_h
    second = URI.decode_www_form(URI.parse(@urls[1]).query).to_h
    assert_equal "de", first["language"]
    assert_equal "DE", first["proxy_country"]
    refute second.key?("language")
  end

  def test_serp_sends_full_urls_only_when_true
    body = JSON.generate("organic" => [])
    client = make_client([{ status: 200, body: body }, { status: 200, body: body }])
    client.serp("hello world", full_urls: true)
    client.serp("hello world", full_urls: false)

    first = URI.decode_www_form(URI.parse(@urls[0]).query).to_h
    second = URI.decode_www_form(URI.parse(@urls[1]).query).to_h
    assert_equal "true", first["full_urls"]
    refute second.key?("full_urls")
  end

  def test_google_local_targets_maps_endpoint
    client = make_client([{ status: 200, body: JSON.generate("results" => []) }])
    out = client.google_local("coffee shops in chicago", proxy_country: "US", gl: "us")

    assert_equal({ "results" => [] }, out)
    assert_includes @urls[0], "/maps/google-local"
    assert_includes @urls[0], "keyword=coffee"
    assert_includes @urls[0], "proxy_country=US"
    assert_includes @urls[0], "gl=us"
    # Unset optional params must not be sent at all.
    refute_includes @urls[0], "pages="
  end

  def test_google_local_sends_pages
    client = make_client([{ status: 200, body: JSON.generate("results" => [], "pagesFetched" => 3) }])
    out = client.google_local("coffee shops in chicago", proxy_country: "US", pages: 3)

    assert_equal 3, out["pagesFetched"]
    assert_includes @urls[0], "pages=3"
    assert_includes @urls[0], "proxy_country=US"
    refute_includes @urls[0], "gl="
  end

  def test_google_lens_sends_tab_and_full_urls
    client = make_client([
      { status: 200, body: JSON.generate("exactMatches" => [], "totalMatches" => 0) },
      { status: 200, body: JSON.generate("visualMatches" => []) },
    ])
    out = client.google_lens("https://example.com/photo.jpg", tab: "exact", full_urls: true)
    client.google_lens("https://example.com/photo.jpg")

    assert_equal [], out["exactMatches"]
    assert_includes @urls[0], "/images/google-lens?"
    assert_includes @urls[0], "tab=exact"
    assert_includes @urls[0], "full_urls=true"
    # Unset optional params must not be sent at all.
    refute_includes @urls[1], "tab="
    refute_includes @urls[1], "full_urls="
  end

  def test_google_images_targets_images_endpoint
    client = make_client([{ status: 200, body: JSON.generate("results" => []) }])
    out = client.google_images("golden retriever puppy", proxy_country: "US", gl: "us")

    assert_equal({ "results" => [] }, out)
    assert_includes @urls[0], "/images/google-search"
    assert_includes @urls[0], "q=golden"
    assert_includes @urls[0], "proxy_country=US"
    assert_includes @urls[0], "gl=us"
    # Unset optional params must not be sent at all.
    refute_includes @urls[0], "max_results="
  end

  def test_google_images_sends_pages
    client = make_client([{ status: 200, body: JSON.generate("results" => [], "pagesFetched" => 3) }])
    out = client.google_images("golden retriever puppy", proxy_country: "DE", pages: 3)

    assert_equal 3, out["pagesFetched"]
    assert_includes @urls[0], "pages=3"
    assert_includes @urls[0], "proxy_country=DE"
    refute_includes @urls[0], "gl="
  end

  def test_google_images_sends_time_range
    client = make_client([{ status: 200, body: JSON.generate("results" => []) }])
    client.google_images("eiffel tower", proxy_country: "US", time_range: "day")

    assert_includes @urls[0], "time_range=day"
    refute_includes @urls[0], "date_from="
    refute_includes @urls[0], "date_to="
  end

  def test_google_images_sends_date_window
    client = make_client([{ status: 200, body: JSON.generate("results" => []) }])
    client.google_images("eiffel tower", date_from: "2026-10-01", date_to: "2026-10-07")

    assert_includes @urls[0], "date_from=2026-10-01"
    assert_includes @urls[0], "date_to=2026-10-07"
    refute_includes @urls[0], "time_range="
  end

  def test_meta_ad_library_targets_ads_endpoint
    client = make_client([{ status: 200, body: JSON.generate("results" => []) }])
    out = client.meta_ad_library("Nike", country: "US")

    assert_equal({ "results" => [] }, out)
    assert_includes @urls[0], "/ads/meta-ad-library"
    assert_includes @urls[0], "advertiser=Nike"
    assert_includes @urls[0], "country=US"
    # Unset optional filters must not be sent at all.
    refute_includes @urls[0], "active_status="
    refute_includes @urls[0], "max_ads="
  end

  def test_oopbuy_search_targets_goods_endpoint
    client = make_client([{ status: 200, body: JSON.generate("results" => []) }])
    out = client.oopbuy_search("running shoes", channel: "taobao", proxy_country: "US")

    assert_equal({ "results" => [] }, out)
    assert_includes @urls[0], "/goods/oopbuy-search"
    assert_includes @urls[0], "keyword=running"
    assert_includes @urls[0], "channel=taobao"
    assert_includes @urls[0], "page=1"
    assert_includes @urls[0], "page_size=20"
    assert_includes @urls[0], "sort=default"
    assert_includes @urls[0], "proxy_country=US"
  end

  def test_ebay_search_targets_marketplace_endpoint
    client = make_client([{ status: 200, body: JSON.generate("results" => [], "exactMatches" => true) }])
    out = client.ebay_search("iphone 13", marketplace: "ebay.de", condition: "used",
                                          sort: "newly_listed", min_price: 100, max_price: 300)

    assert_equal({ "results" => [], "exactMatches" => true }, out)
    assert_includes @urls[0], "/marketplace/ebay-search"
    assert_includes @urls[0], "keyword=iphone"
    assert_includes @urls[0], "marketplace=ebay.de"
    assert_includes @urls[0], "condition=used"
    assert_includes @urls[0], "sort=newly_listed"
    assert_includes @urls[0], "min_price=100"
    assert_includes @urls[0], "max_price=300"
    assert_includes @urls[0], "page_size=60"
    # Unset optional filters must not be sent at all.
    refute_includes @urls[0], "seller="
    refute_includes @urls[0], "free_shipping="
  end

  def test_amazon_product_targets_marketplace_endpoint
    client = make_client([{ status: 200, body: JSON.generate("asin" => "B0BSHF7WHW", "price" => 49.99) }])
    out = client.amazon_product(asin: "B0BSHF7WHW", marketplace: "amazon.com")

    assert_equal({ "asin" => "B0BSHF7WHW", "price" => 49.99 }, out)
    assert_includes @urls[0], "/marketplace/amazon-product"
    assert_includes @urls[0], "asin=B0BSHF7WHW"
    assert_includes @urls[0], "marketplace=amazon.com"
    # Unset optional params must not be sent at all.
    refute_includes @urls[0], "url="
    refute_includes @urls[0], "proxy_country="
  end

  def test_amazon_search_targets_marketplace_endpoint
    client = make_client([{ status: 200, body: JSON.generate("results" => [], "resultsCollected" => 0) }])
    out = client.amazon_search("wireless headphones", marketplace: "amazon.de",
                                                       sort: "price_asc", min_price: 50, max_price: 200)

    assert_equal({ "results" => [], "resultsCollected" => 0 }, out)
    assert_includes @urls[0], "/marketplace/amazon-search"
    assert_includes @urls[0], "keyword=wireless"
    assert_includes @urls[0], "marketplace=amazon.de"
    assert_includes @urls[0], "sort=price_asc"
    assert_includes @urls[0], "min_price=50"
    assert_includes @urls[0], "max_price=200"
  end

  def test_get_image_returns_bytes
    client = make_client([{ status: 200, body: "\x89PNG" }])
    assert_equal "\x89PNG", client.get_image("https://example.com/x.png")
  end

  def test_get_image_dead_image_raises_target_not_found
    client = make_client([{ status: 404, body: "", headers: { "X-Origin-Status" => "404" } }])
    err = assert_raises(ScrapeUnblocker::TargetNotFoundError) do
      client.get_image("https://example.com/gone.jpg")
    end
    assert_equal 404, err.origin_status
  end

  def test_get_image_page_url_raises_unsupported_content
    client = make_client([{ status: 415, body: "The URL returned text/html, not an image." }])
    assert_raises(ScrapeUnblocker::UnsupportedContentError) do
      client.get_image("https://example.com/product/1")
    end
  end

  def test_skyscanner_flights
    client = make_client([{ status: 200, body: JSON.generate("itineraries" => []) }])
    out = client.skyscanner.flights(origin: "London", dest: "Paris")

    assert_equal({ "itineraries" => [] }, out)
    assert_includes @urls[0], "/flights/skyscanner-quotes"
    assert_includes @urls[0], "origin=London"
  end

  def test_southwest_flights
    client = make_client([{ status: 200, body: JSON.generate("itineraries" => []) }])
    out = client.southwest.flights(origin: "DAL", dest: "HOU", depart_date: "2026-10-20",
                                   return_date: "2026-10-27", adults: 2, fare_type: "points")

    assert_equal({ "itineraries" => [] }, out)
    assert_includes @urls[0], "/flights/southwest-quotes"
    assert_includes @urls[0], "origin=DAL"
    assert_includes @urls[0], "dest=HOU"
    assert_includes @urls[0], "depart_date=2026-10-20"
    assert_includes @urls[0], "return_date=2026-10-27"
    assert_includes @urls[0], "adults=2"
    assert_includes @urls[0], "fare_type=points"
    assert_includes @urls[0], "proxy_country=US"
    assert_includes @urls[0], "max_attempts=3"
  end

  def test_southwest_flights_omits_return_date_for_one_way
    client = make_client([{ status: 200, body: JSON.generate("itineraries" => []) }])
    client.southwest.flights(origin: "DAL", dest: "HOU", depart_date: "2026-10-20")

    assert_includes @urls[0], "/flights/southwest-quotes"
    assert_includes @urls[0], "fare_type=dollars"
    refute_includes @urls[0], "return_date="
  end

  def test_error_mapping
    {
      400 => ScrapeUnblocker::InvalidRequestError,
      401 => ScrapeUnblocker::AuthenticationError,
      402 => ScrapeUnblocker::PaymentRequiredError,
      403 => ScrapeUnblocker::BlockedError,
      404 => ScrapeUnblocker::NotFoundError,
      408 => ScrapeUnblocker::BrowserTimeoutError,
      415 => ScrapeUnblocker::UnsupportedContentError,
      422 => ScrapeUnblocker::ValidationError,
      429 => ScrapeUnblocker::RateLimitError,
      503 => ScrapeUnblocker::UpstreamOutageError,
      418 => ScrapeUnblocker::APIError
    }.each do |status, klass|
      client = make_client([{ status: status, body: "nope" }], max_retries: 0)
      err = assert_raises(klass) { client.get_page_source("https://example.com") }
      assert_equal status, err.status_code
    end
  end

  def test_target_not_found_raises_with_the_page
    [404, 410].each do |status|
      client = make_client([{ status: status, body: "<html><h1>Not Found</h1></html>",
                              headers: { "X-Origin-Status" => status.to_s,
                                         "X-Destination-URL" => "https://example.com/gone" } }])
      err = assert_raises(ScrapeUnblocker::TargetNotFoundError) do
        client.get_page_source("https://example.com/gone")
      end
      assert_kind_of ScrapeUnblocker::NotFoundError, err
      assert_equal status, err.status_code
      assert_equal status, err.origin_status
      assert_equal "<html><h1>Not Found</h1></html>", err.html
      assert_equal "https://example.com/gone", err.destination_url
      assert_includes err.message, "billed"
      # Never retried: the target's answer will not change.
      assert_equal 1, @urls.length
    end
  end

  def test_target_not_found_with_cookies_exposes_the_html
    body = JSON.generate(html: "<html>gone</html>", cookies: [], proxy_address: "direct")
    client = make_client([{ status: 404, body: body, headers: { "x-origin-status" => ["404"] } }])
    err = assert_raises(ScrapeUnblocker::TargetNotFoundError) do
      client.get_page_with_cookies("https://example.com/gone")
    end
    assert_equal "<html>gone</html>", err.html
    assert_equal body, err.body
  end

  def test_target_not_found_with_parsed_data_has_no_html
    body = JSON.generate(data: { page_type: "not_found", data: {} })
    client = make_client([{ status: 404, body: body, headers: { "X-Origin-Status" => "404" } }])
    err = assert_raises(ScrapeUnblocker::TargetNotFoundError) { client.get_parsed("https://example.com/gone") }
    # The body is parsed-data JSON, not the target's page.
    assert_nil err.html
    assert_equal body, err.body
    assert_equal 404, err.origin_status
  end

  # Legacy: the API no longer sends this 422, but its mapping stays in place.
  NO_DATA = JSON.generate(
    error: "no_data_extracted",
    detail: "The page was rendered, but no structured data could be extracted from it. " \
            "Not billed. Call without parsed_data to get the HTML."
  )

  def test_no_data_extracted_raises_a_typed_error
    client = make_client([{ status: 422, body: NO_DATA }])
    err = assert_raises(ScrapeUnblocker::NoDataExtractedError) { client.get_parsed("https://example.com") }
    assert_kind_of ScrapeUnblocker::ValidationError, err
    assert_equal 422, err.status_code
    assert_includes err.message, "Not billed"
    assert err.detail.start_with?("The page was rendered")
    # Never retried: the same page yields the same result.
    assert_equal 1, @urls.length
  end

  def test_no_data_extracted_without_detail_still_says_not_billed
    client = make_client([{ status: 422, body: JSON.generate(error: "no_data_extracted") }])
    err = assert_raises(ScrapeUnblocker::NoDataExtractedError) { client.get_parsed("https://example.com") }
    assert_includes err.message, "Not billed"
    assert_nil err.detail
  end

  def test_plain_422_stays_validation_error
    client = make_client([{ status: 422, body: JSON.generate(detail: [{ loc: %w[query url] }]) }])
    err = assert_raises(ScrapeUnblocker::ValidationError) { client.get_page_source("https://example.com") }
    refute_kind_of ScrapeUnblocker::NoDataExtractedError, err
  end

  def test_api_404_without_origin_status_stays_not_found
    client = make_client([{ status: 404, body: "nope" }])
    err = assert_raises(ScrapeUnblocker::NotFoundError) { client.get_page_source("https://example.com") }
    refute_kind_of ScrapeUnblocker::TargetNotFoundError, err
  end

  def test_legacy_200_with_origin_status_returns_the_page
    client = make_client([{ status: 200, body: "<html>gone</html>", headers: { "x-origin-status" => "404" } }])
    assert_equal "<html>gone</html>", client.get_page_source("https://example.com/gone")
  end

  def test_billing_error_subclass_from_body
    {
      "Quota exceeded\n" => ScrapeUnblocker::QuotaExceededError,
      "Credit limit exceeded\n" => ScrapeUnblocker::CreditLimitExceededError,
      "User set budget exceeded\n" => ScrapeUnblocker::BudgetExceededError,
      "Payment failed - update payment method\n" => ScrapeUnblocker::PaymentFailedError,
      "something new we do not know yet" => ScrapeUnblocker::PaymentRequiredError
    }.each do |body, klass|
      client = make_client([{ status: 402, body: body }], max_retries: 0)
      err = assert_raises(klass) { client.get_page_source("https://example.com") }
      assert_kind_of ScrapeUnblocker::PaymentRequiredError, err
      assert_equal 402, err.status_code
      assert_equal body, err.body
    end
  end

  def test_auth_error_subclass_from_body
    {
      "No valid subscription\n" => ScrapeUnblocker::NoSubscriptionError,
      "Unauthorized\n" => ScrapeUnblocker::AuthenticationError
    }.each do |body, klass|
      client = make_client([{ status: 401, body: body }], max_retries: 0)
      err = assert_raises(klass) { client.get_page_source("https://example.com") }
      assert_kind_of ScrapeUnblocker::AuthenticationError, err
      assert_equal 401, err.status_code
    end
  end

  # These clear when the key or billing state changes, never on a retry.
  def test_auth_and_billing_errors_are_not_retried
    [401, 402].each do |status|
      client = make_client([{ status: status, body: "Quota exceeded" }], max_retries: 3)
      assert_raises(ScrapeUnblocker::APIError) { client.get_page_source("https://example.com") }
      assert_equal 1, @urls.length
      @urls.clear
    end
  end

  def test_retries_then_succeeds
    client = make_client(
      [{ status: 503, body: "outage" }, { status: 200, body: "recovered" }],
      max_retries: 2
    )
    assert_equal "recovered", client.get_page_source("https://example.com")
    assert_equal 2, @urls.length
  end
  def test_tiktok_plugin_endpoints
    client = make_client([
      { status: 200, body: JSON.generate("username" => "nasa", "videos" => []) },
      { status: 200, body: JSON.generate("id" => "7665075736742530317") },
      { status: 200, body: JSON.generate("hashtag" => "nasa", "videos" => []) }
    ])
    profile = client.tiktok_profile("nasa", max_videos: 5, video_details: false)
    video = client.tiktok_video("7665075736742530317", include_transcript: true, transcript_language: "eng")
    tag = client.tiktok_hashtag("#nasa", max_videos: 0)

    assert_equal "nasa", profile["username"]
    assert_equal "7665075736742530317", video["id"]
    assert_equal "nasa", tag["hashtag"]
    assert_includes @urls[0], "/social/tiktok-profile"
    assert_includes @urls[0], "username=nasa"
    assert_includes @urls[0], "max_videos=5"
    assert_includes @urls[0], "video_details=false"
    assert_includes @urls[1], "/social/tiktok-video"
    assert_includes @urls[1], "include_transcript=true"
    assert_includes @urls[1], "transcript_language=eng"
    assert_includes @urls[2], "/social/tiktok-hashtag"
    assert_includes @urls[2], "hashtag=%23nasa"
    assert_includes @urls[2], "max_videos=0"
    refute_includes @urls[2], "video_details="
  end

  def test_tiktok_search_and_comments
    client = make_client([
      { status: 200, body: JSON.generate("query" => "space", "results" => []) },
      { status: 200, body: JSON.generate("videoId" => "1", "comments" => []) }
    ])
    assert_equal "space", client.tiktok_search("space", max_results: 30, proxy_country: "US")["query"]
    assert_equal "1", client.tiktok_comments("7665075736742530317", max_comments: 100)["videoId"]
    assert_includes @urls[0], "/social/tiktok-search"
    assert_includes @urls[0], "query=space"
    assert_includes @urls[0], "max_results=30"
    assert_includes @urls[1], "/social/tiktok-comments"
    assert_includes @urls[1], "max_comments=100"
  end

  def test_temu_methods_kept_for_compatibility
    client = make_client([
      { status: 200, body: JSON.generate("urls" => []) },
      { status: 200, body: JSON.generate("name" => "Toy") }
    ])
    product_url = "https://www.temu.com/xyz-g-601099512345678.html"
    assert_equal({ "urls" => [] }, client.temu_search("kids toys", limit: 10, sort: "best_selling"))
    assert_equal({ "name" => "Toy" }, client.temu_product(product_url))
    assert_equal "https://api.scrapeunblocker.com/goods/temu-search?keyword=kids+toys&limit=10&sort=best_selling",
                 @urls[0]
    assert_equal "https://api.scrapeunblocker.com/goods/temu-product?url=#{URI.encode_www_form_component(product_url)}",
                 @urls[1]
  end

  def test_get_page_with_xhr_returns_the_captured_calls
    payload = {
      html: "<html>results</html>",
      xhr: [
        { url: "https://api.example.com/v2/items?page=1", method: "GET", status: 200,
          content_type: "application/json", body: '{"items":[1,2]}' },
        { url: "https://api.example.com/v2/items?page=2", method: "GET", status: 403,
          content_type: nil, body: nil, body_omitted: "binary" }
      ],
      xhr_truncated: false,
      proxy: "us"
    }
    client = make_client([{ status: 200, body: JSON.generate(payload) }])
    steps = [{ action: "click", selector: "#more" }]
    page = client.get_page_with_xhr("https://example.com/search", "/v2/items", steps: steps, proxy_country: "us")

    assert_equal "<html>results</html>", page.html
    assert_equal "us", page.proxy
    refute page.xhr_truncated?
    assert_equal 2, page.xhr.size
    assert_equal({ "items" => [1, 2] }, page.xhr[0].json)
    assert_equal 200, page.xhr[0].status
    assert_nil page.xhr[1].body
    assert_equal "binary", page.xhr[1].body_omitted
    assert_raises(ArgumentError) { page.xhr[1].json }
    query = URI.decode_www_form(URI.parse(@urls[0]).query).to_h
    assert_equal "/v2/items", query["capture_xhr"]
    assert_equal JSON.generate(steps), query["steps"]
    refute query.key?("get_cookies")
  end

  HEADERS_PAGE = {
    html: "<!DOCTYPE html><html>hi</html>",
    status_code: 200,
    final_url: "https://www.example.com/",
    headers: { "content-type" => "text/html", "set-cookie" => ["a=1; Path=/", "b=2"],
               "vary" => "Accept, Cookie" },
    request_headers: { "user-agent" => "Mozilla/5.0", "accept" => "text/html" },
    proxy: "us"
  }.freeze

  def test_get_page_with_headers_returns_status_url_and_headers
    client = make_client([{ status: 200, body: JSON.generate(HEADERS_PAGE) }])
    page = client.get_page_with_headers("https://example.com", proxy_country: "US", time_sleep: 2)

    assert_instance_of ScrapeUnblocker::PageWithHeaders, page
    assert_equal "<!DOCTYPE html><html>hi</html>", page.html
    assert_equal 200, page.status_code
    assert_equal "https://www.example.com/", page.final_url
    assert_equal "text/html", page.headers["content-type"]
    assert_equal ["a=1; Path=/", "b=2"], page.headers["set-cookie"]
    assert_equal "Accept, Cookie", page.headers["vary"]
    assert_equal({ "user-agent" => "Mozilla/5.0", "accept" => "text/html" }, page.request_headers)
    assert_equal "us", page.proxy
    assert_nil page.cookies
    assert_equal JSON.parse(JSON.generate(HEADERS_PAGE)), page.raw
    assert_equal "/getPageSource", URI.parse(@urls[0]).path
    query = URI.decode_www_form(URI.parse(@urls[0]).query).to_h
    assert_equal "https://example.com", query["url"]
    assert_equal "true", query["get_headers"]
    assert_equal "US", query["proxy_country"]
    assert_equal "2", query["time_sleep"]
    %w[get_cookies parsed_data markdown list_elements capture_xhr].each { |other| refute query.key?(other) }
  end

  def test_get_page_with_headers_sends_get_cookies_only_when_asked
    cookies = [{ "name" => "a", "value" => "1", "domain" => ".example.com" }]
    client = make_client([{ status: 200, body: JSON.generate(HEADERS_PAGE.merge(cookies: cookies)) }])
    page = client.get_page_with_headers("https://example.com", get_cookies: true)

    assert_equal cookies, page.cookies
    assert_equal ["a=1; Path=/", "b=2"], page.headers["set-cookie"]
    query = URI.decode_www_form(URI.parse(@urls[0]).query).to_h
    assert_equal "true", query["get_headers"]
    assert_equal "true", query["get_cookies"]
  end

  def test_get_page_with_headers_keeps_unobserved_fields_nil
    payload = { html: "<html>hi</html>", status_code: nil, final_url: nil, headers: nil,
                request_headers: nil, proxy: nil }
    client = make_client([{ status: 200, body: JSON.generate(payload) }])
    page = client.get_page_with_headers("https://example.com")

    assert_equal "<html>hi</html>", page.html
    assert_nil page.status_code
    assert_nil page.final_url
    assert_nil page.headers
    assert_nil page.request_headers
    assert_nil page.proxy
  end

  def test_get_page_with_headers_returns_the_targets_own_error_page
    # A target's 401/451/5xx page is delivered as HTTP 200; its status is in the JSON.
    client = make_client([{ status: 200, body: JSON.generate(HEADERS_PAGE.merge(status_code: 503)) }])
    page = client.get_page_with_headers("https://example.com")

    assert_equal 503, page.status_code
    assert_equal "<!DOCTYPE html><html>hi</html>", page.html
  end

  def test_target_not_found_with_headers_exposes_the_html
    body = JSON.generate(HEADERS_PAGE.merge(html: "<html>gone</html>", status_code: 404))
    client = make_client([{ status: 404, body: body, headers: { "x-origin-status" => ["404"] } }])
    err = assert_raises(ScrapeUnblocker::TargetNotFoundError) do
      client.get_page_with_headers("https://example.com/gone")
    end
    assert_equal 404, err.origin_status
    assert_equal "<html>gone</html>", err.html
    # The target's headers stay reachable through the raw JSON body.
    assert_equal ["a=1; Path=/", "b=2"], JSON.parse(err.body)["headers"]["set-cookie"]
    assert_equal 1, @urls.length
  end

  # Every method that calls /getPageSource, with the arguments it needs and a body it can decode.
  def session_calls
    page = JSON.generate(HEADERS_PAGE)
    {
      get_page_source: [->(c, **o) { c.get_page_source("https://example.com", **o) }, "<html>hi</html>"],
      list_elements: [->(c, **o) { c.get_page_source("https://example.com", list_elements: true, **o) },
                      JSON.generate(url: "https://example.com", count: 0, elements: [])],
      get_markdown: [->(c, **o) { c.get_markdown("https://example.com", **o) }, "# hi"],
      get_parsed: [->(c, **o) { c.get_parsed("https://example.com", **o) },
                   JSON.generate(data: { page_type: "product", source: "schema.org", data: {} })],
      get_page_with_cookies: [->(c, **o) { c.get_page_with_cookies("https://example.com", **o) },
                              JSON.generate(html: "<html>hi</html>", cookies: [], proxy: "us")],
      get_page_with_headers: [->(c, **o) { c.get_page_with_headers("https://example.com", **o) }, page],
      get_page_with_xhr: [->(c, **o) { c.get_page_with_xhr("https://example.com", "/api", **o) },
                          JSON.generate(html: "<html>hi</html>", xhr: [], proxy: "us")]
    }
  end

  def test_session_is_sent_only_when_given
    session_calls.each do |name, (call, body)|
      client = make_client([{ status: 200, body: body }, { status: 200, body: body }])
      call.call(client, session: "cart-42.a_b")
      call.call(client)

      with = URI.decode_www_form(URI.parse(@urls[0]).query).to_h
      without = URI.decode_www_form(URI.parse(@urls[1]).query).to_h
      assert_equal "cart-42.a_b", with["session"], "#{name} sends session"
      refute without.key?("session"), "#{name} omits session when not given"
    end
  end

  def test_session_combines_with_other_options
    client = make_client([{ status: 200, body: "<html>hi</html>" }])
    client.get_page_source("https://example.com", session: "s1", proxy_country: "DE",
                                                  steps: [{ action: "wait", value: 500 }])
    query = URI.decode_www_form(URI.parse(@urls[0]).query).to_h
    assert_equal "s1", query["session"]
    assert_equal "DE", query["proxy_country"]
    assert query.key?("steps")
  end

  def test_session_changed_comes_from_the_header
    session_calls.slice(:get_parsed, :get_page_with_cookies, :get_page_with_headers,
                        :get_page_with_xhr).each do |name, (call, body)|
      client = make_client([
                             { status: 200, body: body, headers: { "X-Session-Changed" => "true" } },
                             { status: 200, body: body },
                             { status: 200, body: body, headers: { "x-session-changed" => ["false"] } }
                           ])
      changed = call.call(client, session: "s1")
      kept = call.call(client, session: "s1")
      other = call.call(client, session: "s1")

      assert_equal true, changed.session_changed, "#{name} reads X-Session-Changed: true"
      assert changed.session_changed?
      assert_equal false, kept.session_changed, "#{name} is false without the header"
      refute kept.session_changed?
      assert_equal false, other.session_changed, "#{name} is false for any value but true"
    end
  end

  def test_session_changed_defaults_to_false_on_result_objects
    refute ScrapeUnblocker::PageResult.from_hash({ "html" => "x" }).session_changed?
    refute ScrapeUnblocker::ParsedPage.from_hash({ "data" => {} }).session_changed?
    refute ScrapeUnblocker::PageWithHeaders.from_hash({ "html" => "x" }).session_changed?
    refute ScrapeUnblocker::CapturedPage.from_hash({ "html" => "x" }).session_changed?
  end

  PNG = "\x89PNG\r\n\x1a\n#{"\x00" * 16}".b.freeze
  JPEG = "\xFF\xD8\xFF\xE0#{"\x00" * 16}".b.freeze

  def image_response(body = PNG, content_type: "image/png", status: 200, headers: {})
    { status: status, body: body,
      headers: { "Content-Type" => content_type, "X-Screenshot-Width" => "1280",
                 "X-Screenshot-Height" => "720" }.merge(headers) }
  end

  def last_query
    URI.decode_www_form(URI.parse(@urls.last).query).to_h
  end

  def test_screenshot_returns_the_png
    client = make_client([image_response])
    shot = client.screenshot("https://example.com")

    assert_instance_of ScrapeUnblocker::Screenshot, shot
    assert_equal PNG, shot.content
    assert_equal Encoding::BINARY, shot.content.encoding
    assert_equal "image/png", shot.content_type
    assert_equal "png", shot.format
    assert_equal 1280, shot.width
    assert_equal 720, shot.height
    refute shot.clipped?
    assert_nil shot.origin_status
    refute shot.session_changed?
    assert_equal "/getPageSource", URI.parse(@urls[0]).path
    # Only the parameters that differ from the API's defaults are sent.
    assert_equal({ "url" => "https://example.com", "screenshot" => "true" }, last_query)
  end

  def test_screenshot_full_page_jpeg_clipped
    %w[jpeg jpg JPEG].each do |fmt|
      client = make_client([image_response(JPEG, content_type: "image/jpeg",
                                                 headers: { "X-Screenshot-Height" => "16000",
                                                            "X-Screenshot-Clipped" => "true" })])
      shot = client.screenshot("https://example.com", full_page: true, format: fmt)

      assert_equal JPEG, shot.content
      assert_equal "jpeg", shot.format
      assert_equal 16_000, shot.height
      assert shot.clipped?
      assert_equal "true", last_query["screenshot_full_page"]
      assert_equal "jpeg", last_query["screenshot_format"]
    end
  end

  def test_screenshot_reports_a_png_that_came_back_as_jpeg
    # A PNG over 10 MB is sent as a JPEG; format follows the Content-Type.
    client = make_client([image_response(JPEG, content_type: "image/jpeg")])
    assert_equal "jpeg", client.screenshot("https://example.com", full_page: true).format
  end

  def test_screenshot_sends_steps_session_and_country
    client = make_client([image_response(headers: { "X-Session-Changed" => "true" })])
    steps = [{ action: "click", selector: "#accept" }, { action: "wait", value: 500 }]
    shot = client.screenshot("https://example.com", steps: steps, session: "s1", proxy_country: "DE")

    assert shot.session_changed?
    query = last_query
    assert_equal JSON.generate(steps), query["steps"]
    assert_equal "s1", query["session"]
    assert_equal "DE", query["proxy_country"]
    refute query.key?("screenshot_format")
    refute query.key?("screenshot_full_page")
  end

  def test_screenshot_without_size_headers
    client = make_client([{ status: 200, body: PNG, headers: { "content-type" => "image/png" } }])
    shot = client.screenshot("https://example.com")
    assert_nil shot.width
    assert_nil shot.height
  end

  def test_screenshot_rejects_an_unknown_format
    client = make_client([])
    assert_raises(ArgumentError) { client.screenshot("https://example.com", format: "gif") }
    assert_empty @urls
  end

  def test_screenshot_save_writes_the_bytes
    require "tmpdir"
    client = make_client([image_response])
    shot = client.screenshot("https://example.com")
    Dir.mktmpdir do |dir|
      path = File.join(dir, "page.png")
      assert_equal path, shot.save(path)
      assert_equal PNG, File.binread(path)
    end
  end

  def test_screenshot_of_a_missing_page_raises_with_the_image
    [404, 410].each do |status|
      client = make_client([image_response(status: status,
                                           headers: { "X-Origin-Status" => status.to_s,
                                                      "X-Destination-URL" => "https://example.com/gone" })])
      err = assert_raises(ScrapeUnblocker::TargetNotFoundError) { client.screenshot("https://example.com/gone") }

      assert_equal status, err.origin_status
      assert_nil err.html
      assert_nil err.body
      assert_equal "https://example.com/gone", err.destination_url
      assert_equal PNG, err.screenshot.content
      assert_equal status, err.screenshot.origin_status
      assert_equal 1280, err.screenshot.width
      assert_equal 1, @urls.length
    end
  end

  def test_screenshot_legacy_200_with_origin_status
    client = make_client([image_response(headers: { "X-Origin-Status" => "404" })])
    shot = client.screenshot("https://example.com/gone")
    assert_equal 404, shot.origin_status
    assert_equal PNG, shot.content
  end

  def test_screenshot_502_is_an_error_not_an_image
    body = "Screenshot failed: the page loaded but could not be captured. Not billed."
    client = make_client([{ status: 502, body: body, headers: { "Content-Type" => "text/plain" } }], max_retries: 0)
    err = assert_raises(ScrapeUnblocker::ServerError) { client.screenshot("https://example.com") }
    assert_equal 502, err.status_code
    assert_equal body, err.body
  end

  def test_screenshot_422_raises_validation_error
    body = JSON.generate(detail: "screenshot=true cannot be combined with parsed_data")
    client = make_client([{ status: 422, body: body }])
    err = assert_raises(ScrapeUnblocker::ValidationError) { client.screenshot("https://example.com") }
    assert_includes err.body, "cannot be combined"
  end

  def test_screenshot_step_failure_raises_validation_error_with_the_step
    body = JSON.generate(error: "step_failed", step_index: 0, action: "click", reason: "not found",
                         selector: "#accept", html: "<html/>")
    client = make_client([{ status: 422, body: body }])
    err = assert_raises(ScrapeUnblocker::ValidationError) do
      client.screenshot("https://example.com", steps: [{ action: "click", selector: "#accept" }])
    end
    assert_equal "#accept", JSON.parse(err.body)["selector"]
  end

  def test_screenshot_403_raises_blocked
    client = make_client([{ status: 403, body: "Blocked" }])
    assert_raises(ScrapeUnblocker::BlockedError) { client.screenshot("https://example.com") }
  end

  def test_screenshot_that_is_not_an_image_raises
    # A host that does not know screenshot=true answers with the page's HTML.
    client = make_client([{ status: 200, body: "<html>hi</html>", headers: { "Content-Type" => "text/html" } }])
    err = assert_raises(ScrapeUnblocker::APIError) { client.screenshot("https://example.com") }
    assert_includes err.message, "text/html"
  end

  def test_get_page_source_404_image_body_is_not_a_screenshot
    # Only a screenshot call turns an image 404 into a #screenshot.
    client = make_client([image_response(status: 404, headers: { "X-Origin-Status" => "404" })])
    err = assert_raises(ScrapeUnblocker::TargetNotFoundError) { client.get_page_source("https://example.com/gone") }
    assert_nil err.screenshot
  end
end
