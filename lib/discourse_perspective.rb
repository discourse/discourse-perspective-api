# frozen_string_literal: true

module DiscoursePerspective
  ANALYZE_COMMENT_ENDPOINT = "/v1alpha1/comments:analyze"
  GOOGLE_API_DOMAIN = "https://commentanalyzer.googleapis.com"
  POST_ANALYSIS_FIELD_PREFIX = "post_perspective"

  class NetworkError < StandardError
  end

  class AnalyzeComment
    def initialize(post, user_id)
      @post = post
      @user_id = user_id || "anonymous"
    end

    def to_json
      # This is a hard limit from Google API. (20000 bytes)
      # https://github.com/conversationai/perspectiveapi/blob/master/2-api/limits.md#character-limit-for-requests
      raw = @post.raw
      raw = raw[0..-5] while raw.bytesize > 20.kilobytes
      payload = {
        comment: {
          text: raw,
        },
        doNotStore: true,
        sessionId: "#{Discourse.base_url}_#{@user_id}",
      }

      case SiteSetting.perspective_toxicity_model
      when "standard"
        payload[:requestedAttributes] = { TOXICITY: { scoreType: "PROBABILITY" } }
      when "severe toxicity (experimental)"
        payload[:requestedAttributes] = { SEVERE_TOXICITY: { scoreType: "PROBABILITY" } }
      end

      payload.to_json
    end
  end

  REQUEST_OPTIONS = { open_timeout: 1, read_timeout: 3, write_timeout: 3 }.freeze

  def self.unload_json(response)
    begin
      json = MultiJson.load(response)
      json == nil ? {} : json
    rescue StandardError
      {}
    end
  end

  SCORE_KEY = "score"
  def self.extract_value_from_analyze_comment_response(response)
    response = self.unload_json(response)
    begin
      Hash[
        response["attributeScores"].map do |attribute|
          [SCORE_KEY, attribute[1].dig("summaryScore", "value") || 0.0]
        end
      ].symbolize_keys
    rescue StandardError
      Hash.new.tap { |dummy| dummy.default = 0.0 }
    end
  end

  def self.flag_on_scores(score, post)
    if score[:score] > SiteSetting.perspective_flag_post_min_toxicity
      PostActionCreator.create(
        Discourse.system_user,
        post,
        :notify_moderators,
        message: I18n.t("perspective_flag_message"),
      )
    end
  end

  def self.post_score_field_name
    case SiteSetting.perspective_toxicity_model
    when "standard"
      "#{POST_ANALYSIS_FIELD_PREFIX}_toxicity"
    when "severe toxicity (experimental)"
      "#{POST_ANALYSIS_FIELD_PREFIX}_severe_toxicity"
    end
  end

  def self.backfill_post_perspective_check(post)
    score = self.score_comment(post)
    post.custom_fields[self.post_score_field_name] = score[:score].to_f
    post.save_custom_fields(true)
  end

  def self.check_post_toxicity(post)
    score = self.score_comment(post)
    self.flag_on_scores(score, post)
    score
  end

  RawContent = Struct.new(:raw, :user_id)

  def self.check_content_toxicity(content, user_id)
    post = RawContent.new(content, user_id)
    score = self.score_comment(post)
    score if score[:score] > SiteSetting.perspective_notify_posting_min_toxicity
  end

  def self.score_comment(post)
    analyze_comment = AnalyzeComment.new(post, post&.user_id)
    connection =
      Faraday.new(url: GOOGLE_API_DOMAIN, request: REQUEST_OPTIONS) do |f|
        f.adapter FinalDestination::FaradayAdapter
      end

    begin
      response =
        connection.post(
          ANALYZE_COMMENT_ENDPOINT,
          analyze_comment.to_json,
          {
            "Accept" => "*/*",
            "Content-Type" => "application/json",
            "User-Agent" => "Discourse/#{Discourse::VERSION::STRING}",
          },
        ) { |request| request.params["key"] = SiteSetting.perspective_google_api_key }
      self.extract_value_from_analyze_comment_response(response.body)
    rescue => e
      raise NetworkError, "Request to Google's Perspective API failed. #{e}"
    end
  end

  def self.should_check_post?(post)
    return false if post.blank? || (!SiteSetting.perspective_enabled?)

    # admin can choose whether to flag private messages. The message will be sent to moderators.
    return false if !SiteSetting.perspective_check_private_message && post&.topic&.private_message?
    # system message bot message or no user
    return false if (post&.user_id).to_i <= 0
    # default not to check secured categories
    if !SiteSetting.perspective_check_secured_categories && post&.topic&.category&.read_restricted?
      return false
    end
    # don't check trashed topics
    return false if !post.topic || post.topic.trashed?

    stripped = post.raw.strip

    # If the entire post is a URI we skip it. This might seem counter intuitive but
    # Discourse already has settings for max links and images for new users. If they
    # pass it means the administrator specifically allowed them.
    uri =
      begin
        URI(stripped)
      rescue StandardError
        nil
      end
    return false if uri

    # Otherwise check the post!
    true
  end
end
