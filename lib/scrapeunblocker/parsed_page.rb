# frozen_string_literal: true

module ScrapeUnblocker
  # Structured data extracted from a page (#get_parsed).
  class ParsedPage
    # @return [String, nil] what the API classified the page as, e.g. "product"
    attr_reader :page_type
    # @return [String, nil] how the data was extracted
    attr_reader :source
    # @return the extracted fields
    attr_reader :data
    # @return [Hash] the full JSON payload as returned by the API
    attr_reader :raw
    # @return [String, nil] the rendered page when #data_extracted? is false
    attr_reader :html
    # @return [String, nil] the API's explanation when #data_extracted? is false
    attr_reader :detail
    # @return [Boolean] true when the call named a sticky +session+ and the API
    #   answered it through another IP than the session's (the
    #   X-Session-Changed header); the session has then moved to the new IP,
    #   unless the call ran in parallel over the session's limit
    attr_reader :session_changed
    alias session_changed? session_changed

    def initialize(page_type:, source:, data:, raw:, data_extracted: true, html: nil, detail: nil,
                   session_changed: false)
      @page_type = page_type
      @source = source
      @data = data
      @raw = raw
      @data_extracted = data_extracted
      @html = html
      @detail = detail
      @session_changed = session_changed
    end

    # @return [Boolean] false when the page rendered but no structured data
    #   could be extracted from it (#data is then empty, #html holds the page)
    def data_extracted?
      @data_extracted
    end

    def self.from_hash(payload, session_changed: false)
      inner = payload["data"].is_a?(Hash) ? payload["data"] : payload
      new(
        page_type: inner["page_type"],
        source: inner["source"],
        data: inner["data"],
        raw: payload,
        data_extracted: payload["data_extracted"] != false,
        html: payload["html"],
        detail: payload["detail"],
        session_changed: session_changed
      )
    end
  end

  # HTML plus the cookies and proxy that served it (#get_page_with_cookies).
  class PageResult
    attr_reader :html, :cookies, :proxy, :raw
    # @return [Boolean] true when the call named a sticky +session+ and the API
    #   answered it through another IP than the session's (the
    #   X-Session-Changed header); the session has then moved to the new IP,
    #   unless the call ran in parallel over the session's limit
    attr_reader :session_changed
    alias session_changed? session_changed

    def initialize(html:, cookies:, proxy:, raw:, session_changed: false)
      @html = html
      @cookies = cookies
      @proxy = proxy
      @raw = raw
      @session_changed = session_changed
    end

    def self.from_hash(payload, session_changed: false)
      new(
        html: payload["html"] || payload["page_source"] || payload["content"],
        cookies: payload["cookies"],
        proxy: payload["proxy"] || payload["proxy_address"],
        raw: payload,
        session_changed: session_changed
      )
    end
  end

  # HTML plus the target's status, final URL and headers (#get_page_with_headers).
  # +headers+ has lowercase names and "set-cookie" as an Array of Strings;
  # +cookies+ is nil unless the call asked for them. Any field the render path
  # could not observe is nil.
  class PageWithHeaders
    attr_reader :html, :status_code, :final_url, :headers, :request_headers, :proxy, :cookies, :raw
    # @return [Boolean] true when the call named a sticky +session+ and the API
    #   answered it through another IP than the session's (the
    #   X-Session-Changed header); the session has then moved to the new IP,
    #   unless the call ran in parallel over the session's limit
    attr_reader :session_changed
    alias session_changed? session_changed

    def initialize(html:, status_code:, final_url:, headers:, request_headers:, proxy:, raw:, cookies: nil,
                   session_changed: false)
      @html = html
      @status_code = status_code
      @final_url = final_url
      @headers = headers
      @request_headers = request_headers
      @proxy = proxy
      @cookies = cookies
      @raw = raw
      @session_changed = session_changed
    end

    def self.from_hash(payload, session_changed: false)
      new(
        html: payload["html"],
        status_code: payload["status_code"],
        final_url: payload["final_url"],
        headers: payload["headers"],
        request_headers: payload["request_headers"],
        proxy: payload["proxy"],
        cookies: payload["cookies"],
        raw: payload,
        session_changed: session_changed
      )
    end
  end

  # One XHR/fetch response the page received (#get_page_with_xhr).
  # +status+ is 0 when the request failed without a response; +body+ is nil
  # when it was not returned, with +body_omitted+ saying why ("binary",
  # "size_limit", "in_flight", "redirect", "unavailable" or "request_failed").
  class XhrCall
    attr_reader :url, :method, :status, :content_type, :body, :body_omitted

    def initialize(url:, method:, status:, content_type: nil, body: nil, body_omitted: nil)
      @url = url
      @method = method
      @status = status
      @content_type = content_type
      @body = body
      @body_omitted = body_omitted
    end

    def self.from_hash(item)
      new(
        url: item["url"].to_s,
        method: (item["method"] || "GET").to_s,
        status: item["status"].to_i,
        content_type: item["content_type"],
        body: item["body"],
        body_omitted: item["body_omitted"]
      )
    end

    # The body parsed as JSON (raises JSON::ParserError / ArgumentError when it is not).
    def json
      raise ArgumentError, "no body (#{body_omitted || 'unavailable'})" if body.nil?

      JSON.parse(body)
    end
  end

  # A page plus the XHR/fetch responses it received (#get_page_with_xhr).
  class CapturedPage
    attr_reader :html, :xhr, :proxy, :raw
    # @return [Boolean] true when the call named a sticky +session+ and the API
    #   answered it through another IP than the session's (the
    #   X-Session-Changed header); the session has then moved to the new IP,
    #   unless the call ran in parallel over the session's limit
    attr_reader :session_changed
    alias session_changed? session_changed

    def initialize(html:, xhr:, xhr_truncated:, proxy:, raw:, session_changed: false)
      @html = html
      @xhr = xhr
      @xhr_truncated = xhr_truncated
      @proxy = proxy
      @raw = raw
      @session_changed = session_changed
    end

    # True when more responses matched than were returned.
    def xhr_truncated?
      @xhr_truncated
    end

    def self.from_hash(payload, session_changed: false)
      new(
        html: payload["html"],
        xhr: (payload["xhr"] || []).map { |item| XhrCall.from_hash(item) },
        xhr_truncated: payload["xhr_truncated"] == true,
        proxy: payload["proxy"],
        raw: payload,
        session_changed: session_changed
      )
    end
  end

  # An image of the rendered page (#screenshot).
  #
  # +content+ is the image bytes (a binary String), +content_type+ the
  # response's Content-Type and +format+ "png" or "jpeg" read from it (a PNG
  # over 10 MB comes back as a JPEG, so check this rather than assuming the
  # format you asked for). +width+ and +height+ are the image size in pixels,
  # nil when the API did not send them. +origin_status+ is the status the
  # target answered with when the API marked it (X-Origin-Status), e.g. 404 on
  # the image of a not-found page; otherwise nil.
  class Screenshot
    attr_reader :content, :content_type, :format, :width, :height, :origin_status
    # @return [Boolean] true when a full-page screenshot was cut at 16,000 px
    #   (X-Screenshot-Clipped)
    attr_reader :clipped
    alias clipped? clipped
    # @return [Boolean] true when the call named a sticky +session+ and the API
    #   answered it through another IP than the session's (the
    #   X-Session-Changed header); the session has then moved to the new IP,
    #   unless the call ran in parallel over the session's limit
    attr_reader :session_changed
    alias session_changed? session_changed

    def initialize(content:, content_type:, format:, width:, height:, clipped: false, origin_status: nil,
                   session_changed: false)
      @content = content
      @content_type = content_type
      @format = format
      @width = width
      @height = height
      @clipped = clipped
      @origin_status = origin_status
      @session_changed = session_changed
    end

    # Write the image bytes to +path+ and return +path+.
    def save(path)
      File.binwrite(path, content)
      path
    end

    # Build from the response body and headers (a Hash with lowercase names).
    def self.from_response(body, headers)
      content_type = headers["content-type"].to_s
      new(
        content: body.to_s.b,
        content_type: content_type,
        format: image_format(content_type),
        width: int_header(headers["x-screenshot-width"]),
        height: int_header(headers["x-screenshot-height"]),
        clipped: headers["x-screenshot-clipped"].to_s.strip.downcase == "true",
        origin_status: int_header(headers["x-origin-status"]),
        session_changed: headers["x-session-changed"].to_s.strip.downcase == "true"
      )
    end

    # "png" or "jpeg" from a Content-Type, else nil.
    def self.image_format(content_type)
      case content_type.split(";").first.to_s.strip.downcase
      when "image/png" then "png"
      when "image/jpeg", "image/jpg" then "jpeg"
      end
    end

    def self.int_header(value)
      return nil if value.nil?

      Integer(value.to_s.strip, exception: false)
    end
    private_class_method :image_format, :int_header
  end
end
