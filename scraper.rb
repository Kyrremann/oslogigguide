#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative './models'

require 'json'
require 'date'
require 'github/markup'
require 'httparty'
require 'ostruct'
require 'rss'
require 'uri'

urls = [
  {
    'url': 'https://www.blaaoslo.no/api/eventsEdge',
    'type': '',
    'name': 'Blå'
  },
  {
    'url': 'https://www.rockefeller.no/api/eventsEdge',
    'type': '',
    'name': 'Rockefeller'
  },
  {
    'url': 'https://www.kafe-haerverk.com/api/events',
    'type': '',
    'name': 'Kafe Hærverk'
  },
  {
    'url': 'https://www.broadcast.events/api/domain/events?venueId=LT4bwNdGbn',
    'type': '',
    'name': 'Vulkan Arena'
  },
  {
    'url': 'https://www.broadcast.events/api/domain/events?venueId=HuvlhSJTaz',
    'type': '',
    'name': 'Parkteatret'
  },
  {
    'url': 'https://www.broadcast.events/api/domain/events?venueId=wrSVGQ5bAi',
    'type': '',
    'name': 'SubScene'
  },
  {
    'url': 'https://demo.broadcastapp.no/api/layoutWidgetCors?limit=99&venue=mTP5efb3tQ&recommended=false&hostname=www-brewgata-no.filesusr.com&city=Oslo',
    'type': 'broadcast',
    'name': 'Brewgata'
  },
  {
    'url': 'https://demo.broadcastapp.no/api/layoutWidgetCors?limit=99&venue=EBIs19AJFr&recommended=false&hostname=www-revolveroslo-no.filesusr.com&city=Oslo',
    'type': 'broadcast',
    'name': 'Revolver'
  },
  {
    'url': 'https://demo.broadcastapp.no/api/layoutWidgetCors?limit=99&venue=none&recommended=false&hostname=www.vaterlandoslo.no&city=Oslo&key=zXg-2T9s4NWH_NLD6R5KjsDgtT3aeWL2',
    'type': 'broadcast',
    'name': 'Vaterland'
  },
  {
    'url': 'https://demo.broadcastapp.no/api/layoutWidgetCors?limit=99&venue=APJXjIH1ND&recommended=false&hostname=www-lufthavna-no.filesusr.com&city=Oslo',
    'type': 'broadcast',
    'name': 'MIR'
  }
]

ticketmaster_sources = [
  {
    'url': 'https://app.ticketmaster.com/discovery/v2/events.json',
    'name': 'Ticketmaster Oslo'
  }
]

old_events = Dir.entries('_data/events').select { |f| File.file?("_data/events/#{f}") }.map { |f| f.sub('.json', '') }
events = []

# Scrape events from all sources
urls.each do |source|
  response = HTTParty.get(source[:url])
  payload = JSON.parse(response.body)
  if source[:type] == 'broadcast'
    payload['results'].each do |event|
      events << Event.from_broadcast(event)
    end
  else
    payload.each do |event|
      events << Event.from_events_edge(event)
    end
  end
end

# Scrape Ticketmaster (early-warning source). Paginates and respects rate limits.
api_key = ENV['TICKETMASTER_API_KEY']
if api_key.nil? || api_key.empty?
  puts 'TICKETMASTER_API_KEY not set, skipping Ticketmaster.'
else
  ticketmaster_events = []
  ticketmaster_sources.each do |source|
    page = 0
    loop do
      query = {
        apikey: api_key,
        city: 'Oslo',
        countryCode: 'NO',
        locale: '*',
        classificationName: 'music',
        size: 100,
        sort: 'date,asc',
        page: page
      }

      response = HTTParty.get(source[:url], query: query)
      raise "Ticketmaster: HTTP #{response.code}" unless response.success?

      payload = JSON.parse(response.body)
      results = payload.dig('_embedded', 'events') || []

      if ENV['TM_DEBUG']
        results.each_with_object(Hash.new(0)) { |e, h| h[e.dig('_embedded', 'venues', 0, 'name')] += 1 }
               .sort_by { |_, c| -c }
               .each { |name, count| puts "[TM debug] #{name}: #{count}" }
      end

      results.each do |event|
        tm_event = Event.from_ticketmaster(event)
        ticketmaster_events << tm_event if tm_event
      end

      total_pages = payload.dig('page', 'totalPages') || 1
      page += 1
      break if page >= total_pages || results.empty?

      sleep 0.3 # stay under 5 req/sec
    end
  end

  ticketmaster_events.reject!(&:nil?)

  puts "Scraped #{ticketmaster_events.length} Ticketmaster events."

  by_ticket = events.select(&:ticket_key).to_h { |e| [e.ticket_key, e] }
  by_name = events.to_h { |e| [e.match_key, e] }
  merged = []

  ticketmaster_events.each do |tm_event|
    match = by_ticket[tm_event.ticket_key] || by_name[tm_event.match_key]
    if match
      next if merged.include?(match)

      merged << match
      next unless old_events.include?(tm_event.id)

      tm_event.merge_from(match)
      events.delete(match)
    end
    events << tm_event
  end
end

events.sort_by!(&:start_time)

File.open('_data/metadata.json', 'w') do |file|
  file.puts({ updated_at: DateTime.now }.to_json)
end

puts "Scraped #{events.length} events."

# Compare with old events to find new or updated ones
new_events = events.reject { |event| old_events.include?(event.id) }

p "Found #{new_events.length} new events."

updated_events = events.select do |event|
  next false unless old_events.include?(event.id)

  old_event = JSON.parse(File.read("_data/events/#{event.id}.json"))
  event.has_changed(old_event)
end

p "Found #{updated_events.length} updated events."

new_events.concat(updated_events)

if new_events.length < 10
  p "Less than 10 new/updated events, adding #{10 - new_events.length} older events to feed."
  events.last(10 - new_events.length).concat(new_events)
end

new_events.sort_by!(&:start_time)

rss = RSS::Maker.make('atom') do |maker|
  maker.channel.author = 'Kyrre Havik'
  maker.channel.title = 'Oslo Gig Guide'
  link = maker.channel.links.new_link
  link.href = 'https://kyrremann.no/oslogigguide/'
  link.rel = 'alternate'
  link.type = 'text/html'
  link = maker.channel.links.new_link
  link.href = 'https://kyrremann.no/oslogigguide/feed.xml'
  link.type = 'application/atom+xml'
  link.rel = 'self'
  maker.channel.about = 'https://kyrremann.no/plog/feed.xml'
  maker.channel.subtitle = 'Latest gigs and events in Oslo, Norway'
  maker.channel.updated = Time.now.to_s

  new_events.each do |event|
    change = ''

    if event.updated
      field, old_value = event.change
      new_value = field == 'venue' ? event.venue.name : event.send(field)
      change = %(<p>#{field} changed from "#{old_value}" to "#{new_value}".</p>)
    end

    maker.items.new_item do |item|
      name = event.updated ? "#{event.name} (updated)" : event.name
      item.id = event.id
      item.title = name + event.start_time.strftime(' (%Y-%m-%d)')
      item.link = "https://kyrremann.no/oslogigguide/##{event.id}"
      item.summary = "#{name} at #{event.venue.name} on #{event.start_time.strftime('%Y-%m-%d %H:%M')}"
      item.content.type = 'html'
      item.content.content = <<~DESC
        #{change}
        <p>
        Venue: #{event.venue.name}<br/>
        Start: #{event.start_time.strftime('%Y-%m-%d %H:%M')}<br/>
        Tags: #{event.tags.join(', ')}
        </p>
        <br/>
        <p>
        #{GitHub::Markup.render('README.markdown', event.description)}
        </p>
        <br/>
        <p>
        Tickets: <a href=\"#{event.ticket_url}\">#{URI.parse(event.ticket_url).host}</a><br/>
        </p>
      DESC
      item.updated = event.updated_at
    end
  end
end

File.open('feed.xml', 'w') do |file|
  file.puts rss
end

puts "Generated RSS feed with #{new_events.length} new events."

puts 'Done generating feed. Saving events to files...'

events.each do |event|
  File.open("_data/events/#{event.id}.json", 'w') do |file|
    file.puts event.to_json
  end
end

sorted_id = events.map(&:id)
File.open('_data/sorted_events.json', 'w') do |file|
  file.puts sorted_id.to_json
end

puts 'Finished saving events to files.'

past_events = []
old_events.each do |id|
  file_path = "_data/events/#{id}.json"
  event = JSON.parse(File.read(file_path), object_class: OpenStruct)
  end_time = DateTime.parse(event.end_time.to_s)
  past_events << file_path if end_time < DateTime.now
end

puts "Deleting #{past_events.size} from repo"

past_events.each do |path|
  File.delete(path)
end

puts 'Cleanup of old events finished'
