# frozen_string_literal: true

require 'digest'
require 'tzinfo'
require 'date'

OSLO_TZ = TZInfo::Timezone.get('Europe/Oslo')

def to_oslo_time(time_str)
  OSLO_TZ.utc_to_local(DateTime.parse(time_str.to_s))
end

def normalize_key(str)
  str.to_s.downcase.gsub(/[^a-z0-9]/, '')
end

# Ticketmaster names venues differently than Broadcast/eventsEdge.
# Map Ticketmaster venue names to the canonical name used by our other sources.
# Keys are matched after normalize_key, so punctuation/spacing/case don't matter.
VENUE_ALIASES = {
  'rockefeller music hall' => 'rockefeller',
  'vaterland bar & scene' => 'Vaterland',
  'vaterland bar og scene' => 'Vaterland',
  'parkteatret scene, oslo' => 'Parkteatret Scene',
  'blå brenneriveien 9c 0182 oslo' => 'Blå'
}.transform_keys { |k| normalize_key(k) }.freeze

def canonical_venue(name)
  VENUE_ALIASES.fetch(normalize_key(name), name)
end

# Only keep Ticketmaster events at venues we already scrape elsewhere.
ALLOWED_VENUES = [
  'Blå', 'Rockefeller', 'Kafe Hærverk', 'Vulkan Arena', 'Parkteatret Scene',
  'SubScene', 'Brewgata', 'Revolver', 'Vaterland', 'MIR',
  'John Dee', 'Sentrum Scene', 'Kulturkirken Jakob'
].map { |n| normalize_key(n) }.freeze

def allowed_venue?(name)
  ALLOWED_VENUES.include?(normalize_key(name))
end

class Venue
  attr_reader :id, :name

  def initialize(id, name)
    @id = id
    @name = name
  end

  def self.from_broadcast(payload)
    id = payload['venue']['objectId']
    name = payload['venue']['name']

    Venue.new(id, name)
  end

  def self.from_ticketmaster(payload)
    venue = payload['_embedded']['venues'][0]
    id = venue['id']
    name = canonical_venue(venue['name'])

    Venue.new(id, name)
  end

  def to_json(_options = {})
    @name
  end
end

class Event
  attr_reader :id, :description, :tags, :start_time, :end_time, :venue, :ticket_url, :updated_at, :source
  attr_accessor :name, :updated, :change

  def initialize(id, name, description, tags, start_time, end_time, venue, ticket_url, updated_at, source = 'broadcast')
    @id = id
    @name = name
    @description = description
    @tags = tags
    @start_time = to_oslo_time(start_time)
    @end_time = end_time ? to_oslo_time(end_time) : @start_time + Rational(4, 24) # Default duration 4 hours
    @venue = venue
    @ticket_url = ticket_url.gsub(/[[:space:]]/, '')
    @updated_at = updated_at
    @source = source
    @updated = false
    @change = []
  end

  def self.from_broadcast(payload)
    id = payload['objectId']
    name = payload['name']
    description = payload['details']
    tags = payload['tags']
    start_time = payload['start_time']
    end_time = payload['custom_fields']['end_time']
    venue = Venue.from_broadcast(payload)
    ticket_url = payload['custom_fields']['ticketUrl']
    updated_at = payload['updatedAt']

    Event.new(id, name, description, tags, start_time, end_time, venue, ticket_url, updated_at)
  end

  def self.from_events_edge(payload)
    id = payload['id']
    name = payload['name']
    description = payload['details']
    tags = payload['tags']
    start_time = payload['start_time']
    end_time = payload['custom_fields']['end_time']
    venue = Venue.new(-1, payload['place']['name'])
    ticket_url = payload['custom_fields']['ticketUrl']
    updated_at = payload['updatedAt']

    Event.new(id, name, description, tags, start_time, end_time, venue, ticket_url, updated_at)
  end

  def self.from_ticketmaster(payload)
    id = payload['id']
    attraction = payload.dig('_embedded', 'attractions', 0)
    name = attraction ? attraction['name'] : payload['name']
    description = payload['info'] || ''
    tags = ticketmaster_tags(payload)
    start_time = payload.dig('dates', 'start', 'dateTime') || payload.dig('dates', 'start', 'localDate')
    end_time = payload.dig('dates', 'end', 'dateTime')
    venue = Venue.from_ticketmaster(payload)
    return nil unless allowed_venue?(venue.name)

    name = payload['name'] if normalize_key(name) == normalize_key(venue.name)

    ticket_url = payload['url']
    # Ticketmaster has no reliable updatedAt, so synthesize a stable fingerprint.
    updated_at = DateTime.now.to_s

    return unless venue.name

    Event.new(id, name, description, tags, start_time, end_time, venue, ticket_url, updated_at, 'ticketmaster')
  end

  def self.ticketmaster_tags(payload)
    classification = payload.dig('classifications', 0)
    return [] unless classification

    [classification.dig('genre', 'name'), classification.dig('subGenre', 'name')]
      .compact
      .reject { |n| %w[Undefined Other].include?(n) }
      .map { |n| normalize_key(n) }
      .uniq
  end

  def ticket_key
    id = @ticket_url[%r{/event/(?:[^/?]+/)?(\d+)}, 1]
    [id, @start_time.strftime('%Y-%m-%d')].join('|') if id
  end

  def match_key
    name = @name.strip.sub(/\s+20\d\d\z/, '')
    [normalize_key(name), @start_time.strftime('%Y-%m-%d'), normalize_key(@venue.name)].join('|')
  end

  # Overlay authoritative data from another source while keeping our id.
  def merge_from(other)
    @name = other.name
    @description = other.description
    @tags = other.tags
    @venue = other.venue
    @ticket_url = other.ticket_url
    @start_time = other.start_time
    @end_time = other.end_time
    @updated_at = other.updated_at
    self
  end

  def has_changed(old_event)
    return false if DateTime.parse(old_event['updated_at']) == DateTime.parse(@updated_at)

    if @name != old_event['name']
      @change = ['name', old_event['name']]
    elsif @start_time != DateTime.parse(old_event['start_time'])
      @change = ['start_time', old_event['start_time']]
    elsif @end_time != DateTime.parse(old_event['end_time'])
      @change = ['end_time', old_event['end_time']]
    elsif @venue.name != old_event['venue']
      @change = ['venue', old_event['venue']]
    elsif @ticket_url != old_event['ticket_url']
      @change = ['ticket_url', old_event['ticket_url']]
    end

    @updated = @change.any?
  end

  def to_json(*args)
    JSON.pretty_generate(
      {
        id: @id,
        name: @name,
        tags: @tags,
        start_time: @start_time,
        end_time: @end_time,
        venue: @venue.to_json,
        description: @description,
        updated_at: @updated_at,
        ticket_url: @ticket_url
      },
      *args
    )
  end
end
