#!/usr/bin/env ruby
require 'telegram/bot'
require_relative 'miko'

$stdout.sync = true

puts "Telegram bot gem version: #{Telegram::Bot::VERSION}"
puts "Using API_TOKEN that ends with ...#{ENV['API_TOKEN'][-10..]}"

def check_command(command)
  return unless `which #{command}`.empty?

  puts "Requires #{command} to be installed"
  exit 1
end

requirements = %w[git-magic ffmpeg miko-transcribe]
requirements.each { |command| check_command(command) }

`git config --global --replace-all safe.directory /app/ANX`
`git config --global user.email "miko@mikop.com"`
`git config --global user.name "Miko Itself"`
# The deploy key works over SSH, while the notes folder keeps its https remote for use outside Miko
`git config --global url."git@github.com:".insteadOf https://github.com/`

notes_folder = '/app/ANX'
puts "Writing notes to folder #{notes_folder}"

owner_id = Integer(ENV.fetch('OWNER_ID'))
saved_notes = {}
messages_count = 0
pushed = true
running = true

Telegram::Bot::Client.run(ENV['API_TOKEN']) do |bot|
  puts 'Bot started!'

  Signal.trap('INT') do
    running = false
    bot.stop
  end

  handle = lambda do |message|
    next unless message.respond_to?(:chat)
    next puts("Ignoring a message from #{message.from&.id.inspect}") unless message.from&.id == owner_id

    id = message.chat.id
    say = ->(text, **options) { Miko.split(text).each { |part| bot.api.send_message(chat_id: id, text: part, **options) } }

    name = [message.from.first_name, message.from.last_name].compact.join(' ')
    text = message.text
    recording = message.voice || message.audio || message.video_note
    # What to answer once the note is safe
    answer = nil

    if recording
      begin
        file = bot.api.get_file(file_id: recording.file_id)
        spoken = Miko.transcribe(Miko.download(ENV['API_TOKEN'], file['result']['file_path']))
        spoken = spoken.empty? ? nil : "🎤 #{spoken}"
        answer = spoken || "I didn't hear any words in that one"
      rescue StandardError => e
        puts "Transcription error: #{Miko.redact(e.message)}"
        answer = "I couldn't transcribe that, so the audio isn't in your notes. Send it again?"
      end
      text = [spoken, message.caption].compact.join("\n") if spoken || message.caption
      # An edited caption must not wipe the words heard the first time
      text = nil if spoken.nil? && message.edit_date
    elsif text.nil?
      text = message.caption
      answer = text ? 'I kept the caption, but I can only keep text and audio' : 'I can only keep text and audio for now'
    end

    user_message = "> #{name}:\n#{text}"
    puts user_message

    if text == '/start'
      say.("Hello #{name}! I'm Miko, is nice to meet you desu")
      next
    elsif message.text&.match?(/\Aanx(?=\s|\z)/i)
      say.(Miko.anx(message.text))
      next
    end

    if text
      path, old = saved_notes[message.message_id]
      unless message.edit_date && path && Miko.replace_note(path, old, user_message)
        path = Miko.save_note(notes_folder, user_message)
      end
      saved_notes[message.message_id] = [path, user_message]
    end

    say.(answer, reply_to_message_id: message.message_id) if answer
    next unless text

    messages_count += 1
    next unless messages_count % 3 == 1

    was_pushed = pushed
    pushed = Miko.sync(notes_folder)
    say.("#{['mmm', 'eto', 'well', "that's", 'emm', 'you see'].sample}...")
    say.("Your notes are saved here, but I can't push them to GitHub. Check my logs?") if was_pushed && !pushed
  rescue Telegram::Bot::Exceptions::ResponseError => e
    puts "Telegram API error: #{Miko.redact(e.message)}"
  rescue StandardError => e
    puts "Unexpected error: #{Miko.redact(e.message)}"
  end

  # Same client on every retry: it remembers which messages were already handled.
  while running
    begin
      bot.listen(&handle)
    rescue Faraday::Error, Telegram::Bot::Exceptions::ResponseError => e
      puts "Connection problem, retrying in 10s: #{e.class}"
      sleep 10
    end
  end
end
