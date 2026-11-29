# frozen_string_literal: true

require "date"
require "nokogiri"
require "time"

require_relative "litellm"
require_relative "mistral/deprecated_cards"
require_relative "mistral/model_cards"

module LlmCostTracker
  module Pricing::Scrape
    module Providers
      class Mistral < Litellm
        source_url SOURCE_URL
        min_models 10
        max_price 1000.0
        anchors "mistral-large-latest", "mistral-medium-latest", "mistral-small-latest"

        PRICING_SOURCE_URL = "https://docs.mistral.ai/inference/pricing"
        MODELS_SOURCE_URL = "https://docs.mistral.ai/models"
        TIER_SOURCES = {
          "batch" => ["https://docs.mistral.ai/inference/batch-processing", /at a (\d+)% discount/],
          "priority" => ["https://docs.mistral.ai/inference/priority-tier",
                         /multiplier is ([\d.]+)x standard list pricing/],
          "data_residency" => ["https://docs.mistral.ai/inference/regional-inference",
                               /billed at <strong[^>]*>([\d.]+)[x×] standard list pricing/]
        }.freeze
        CACHE_SOURCE = ["https://docs.mistral.ai/inference/conversations/advanced/prompt-caching",
                        /billed at (\d+)% of the standard input token price/].freeze
        SOURCE_URLS = [source_url, MODELS_DEV_URL, PRICING_SOURCE_URL, MODELS_SOURCE_URL, CACHE_SOURCE.first,
                       *TIER_SOURCES.values.map(&:first)].freeze
        PRICE_COLUMNS = {
          "Input" => "input", "Price" => "input", "Cached input" => "cache_read_input", "Output" => "output"
        }.freeze
        REQUIRED = {
          "chat" => %w[input output], "responses" => %w[input output], "embedding" => %w[input], "ocr" => %w[ocr_page],
          "audio_transcription" => %w[transcription_minute], "audio_speech" => %w[text_to_speech_character],
          "moderation" => %w[input]
        }.freeze
        MODEL_CARD = %r{\Ahttps://docs\.mistral\.ai/models/(?:model-cards/)?(?<card>[a-z0-9-]+)\z}
        PRICE = %r{\A(?:\$(?<amount>\d+(?:\.\d+)?)(?: (?<unit>/1000 Pages|/Min|/M Chars))?|(?<free>Free))\z}
        UNIT_COLUMNS = {
          "/1000 Pages" => %w[input ocr_page], "/Min" => %w[input transcription_minute],
          "/M Chars" => %w[input text_to_speech_character]
        }.freeze
        MODEL_LINK = %r{/models/([a-z0-9-]+)\z}
        CARD_MINUTE_PRICE = %r{\\"priceUsd\\":(\d+(?:\.\d+)?),\\"priceEur\\":[\d.]+,\\"unit\\":\\"/Min\\"}
        UNCONFIRMED_NOTE = "- `mistral`: models.dev was unreachable or invalid, so no LiteLLM-only row was written"

        def self.followup_urls(pages)
          cards = pages.fetch(MODELS_SOURCE_URL).scan(%r{href="/models/([a-z0-9-]+)"}).flatten.uniq
          cards.map { |card| "#{MODELS_SOURCE_URL}/#{card}" }
        end

        def call(html:, source_url: self.class.source_url, scraped_at: Time.now.utc.iso8601)
          read_cards(html)
          retiring, retired_cards = DeprecatedCards.call(html.fetch(MODELS_SOURCE_URL), Date.parse(scraped_at))
          retired, ambiguous = retirement(retired_cards)
          rows, models = priced_models(html, scraped_at, retired + ambiguous)
          validate!(models.except(*retired))
          Result.new(
            source_url:,
            scraped_at:,
            models:,
            deprecated_models: retired,
            service_charges: {},
            notes: row_notes(rows, ambiguous),
            retiring_models: retiring_ids(html, retiring, models)
          )
        end

        private

        def read_cards(html)
          @listed = listed_prices(Nokogiri::HTML(html.fetch(PRICING_SOURCE_URL)))
          @cards_by_stem = cards_by_stem(@listed.keys)
          cards = ModelCards.new(card_pages(html), @listed)
          @api_names = cards.api_names
          @renamed = cards.renamed
          @cards_by_name = @api_names.slice(*@listed.keys).flat_map { |card, ids| ids.product([card]) }.to_h
        end

        def card_pages(html) = self.class.followup_urls(html).to_h { |url| [url.split("/").last, html[url]] }

        def priced_models(html, scraped_at, unwritten)
          official = official_models(self.class.parse_json(html.fetch(SOURCE_URL)))
          rows = self.class.confirmed_rows("mistral", html, official, scraped_at)
          rows &&= with_card_minutes(with_card_names(rows, official, html), html)
          [rows, with_tiers(with_cached_input(official, html).merge(rows.to_h.except(*unwritten)), html)]
        end

        def with_cached_input(models, html)
          share = documented_factor(html.fetch(CACHE_SOURCE.first), CACHE_SOURCE.last, "cache") / 100
          models.transform_values do |fields|
            fields["input"] ? { "cache_read_input" => (fields["input"] * share).round(6) }.merge(fields) : fields
          end
        end

        def row_notes(rows, ambiguous)
          return [UNCONFIRMED_NOTE] unless rows

          (rows.keys & ambiguous).map do |id|
            "- `mistral/#{id}`: named on both a retired and a current Mistral model card; not written"
          end
        end

        def with_card_names(rows, official, html)
          listed = JSON.parse(html.fetch(MODELS_DEV_URL)).dig("mistral", "models") || {}
          own_api_names.each_with_object(rows.dup) do |ids, named|
            row = rows.values_at(*ids).compact.first or next
            (ids - official.keys).each { |id| named[id] ||= row if models_dev_agrees?(listed[id], row) }
          end
        end

        def own_api_names
          shared = @api_names.values.flatten.tally.select { |_id, cards| cards > 1 }.keys
          @api_names.values.map { |ids| ids - shared }
        end

        def models_dev_agrees?(listing, row)
          theirs = listing&.dig("cost")&.values_at("input", "output") or return true
          row.values_at("input", "output").zip(theirs).none? { |pair| self.class.differ?(*pair.map(&:to_f)) }
        end

        def with_card_minutes(rows, html)
          @api_names.each_with_object(rows.dup) do |(card, ids), priced|
            minute = html.fetch("#{MODELS_SOURCE_URL}/#{card}")[CARD_MINUTE_PRICE, 1] or next
            (ids & rows.keys).each { |id| priced[id] = rows[id].merge("transcription_minute" => Float(minute)) }
          end
        end

        def official_models(catalogue)
          catalogue.each_with_object({}) do |(key, entry), collected|
            required = entry.is_a?(Hash) && REQUIRED[entry["mode"]]
            next unless key.start_with?("mistral/") && required

            id = key.delete_prefix("mistral/")
            fields = listed_fields(id, entry)
            collected[id] = fields if required.all? { |field| fields.key?(field) }
          end
        end

        def retirement(retired)
          ids = retired.flat_map { |_card, names| names }.uniq
          live = @api_names.except(*retired.map(&:first)).values.flatten
          [ids - live, ids & live]
        end

        def retiring_ids(html, retiring, models)
          cards = retiring.map(&:first)
          sourced = self.class.parse_json(html.fetch(SOURCE_URL)).filter_map do |key, entry|
            key.delete_prefix("mistral/") if key.start_with?("mistral/") && cards.include?(source_card(entry))
          end
          named = retiring.flat_map { |_card, names| names }
          (named + sourced).reject(&:empty?).uniq - models.keys
        end

        def with_tiers(models, html)
          tiers = TIER_SOURCES.to_h do |tier, (url, pattern)|
            factor = documented_factor(html.fetch(url), pattern, tier)
            [tier, tier == "batch" ? 1 - (factor / 100) : factor]
          end
          tiers["priority_data_residency"] = tiers.fetch("priority") * tiers.fetch("data_residency")
          models.transform_values do |fields|
            applied = fields.key?("output") ? tiers : tiers.except("priority", "priority_data_residency")
            applied.reduce(fields) { |priced, (tier, factor)| priced.merge(tier_prices(fields, tier, factor)) }
          end
        end

        def listed_fields(id, entry)
          stem = id[/\A(.+)-(?:latest|\d{4})\z/, 1]
          card = @cards_by_name[id] || source_card(entry) || @cards_by_stem[stem]
          card ||= @cards_by_stem[stem.delete_prefix("mistral-")] if id.end_with?("-latest")
          fields = @listed.fetch(card, {})
          entry["mode"] == "ocr" && fields.key?("input") ? { "ocr_page" => fields["input"] } : fields
        end

        def source_card(entry) = MODEL_CARD.match(entry["source"].to_s)&.[](:card).then { @renamed.fetch(_1, _1) }

        def cards_by_stem(cards)
          cards.group_by { |card| card.sub(/-\d{2}-\d{2}\z/, "").split("-").grep_v(/\A\d+\z/).join("-") }
               .filter_map { |stem, group| [stem, group.first] if group.one? }.to_h
        end

        def listed_prices(doc)
          doc.css(".sr-only").remove
          doc.css("table").each_with_object({}) do |table, listed|
            fields = table.css("th").map { |header| PRICE_COLUMNS[header.text.strip.capitalize] }
            table.css("tr").each do |row|
              link = row.at_css("a[href*='/models/']") or next
              listed[link["href"][MODEL_LINK, 1]] = row_prices(row, fields, link["href"])
            end
          end
        end

        def row_prices(row, fields, href)
          prices = fields.zip(row.css("td")).filter_map { |field, cell| listed_price(field, cell) }.to_h
          return prices unless prices.empty? && row.text.include?("$")

          raise Error, "Mistral pricing row for #{href} has no price the scraper reads"
        end

        def listed_price(field, cell)
          price = PRICE.match((cell&.at_css("ins") || cell)&.text.to_s.strip)
          column, dimension = UNIT_COLUMNS.fetch(price[:unit], [field, field]) if price
          [dimension, price[:free] ? 0.0 : Float(price[:amount])] if field && column == field
        end
      end
    end
  end
end
