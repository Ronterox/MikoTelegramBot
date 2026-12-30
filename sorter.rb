require 'date'
require 'digest'
require 'fileutils'
require_relative 'fun'

# Moves chat notes and finished tasks into the notes they are about, going by the names of those notes.
# Safe to run again at any time: every moved note carries an id, and a known id is never filed twice.
#   ruby sorter.rb FOLDER [--preview]
module Sorter
  TASK = %r{\A(\d\d/\d\d/\d\d \d\d:\d\d:\d\d) ║ (.*?)(?: @done\(.*)?\s*\z}
  LINK = /\[\[([^\]|#]+)[^\]]*\]\]/
  # Also in Fun.notes, which reads the moved notes back
  ENTRY = Fun::ENTRY
  HEADING = '## Sorted by Miko'
  # Read by coding agents as orders or shown as a front page, so never a place for notes
  INSTRUCTIONS = /\A(CLAUDE|AGENTS|(?i:readme))\z/
  BAD_NAME = %r{\A[.\s]|[/\\#^\[\]|:\n]|\A(miko links|chat-\d{4}-\d\d-\d\d)\z}i

  # key is the same for identical notes of one day, id is not. body and raw are bytes, exactly as they were written.
  Item = Struct.new(:id, :key, :kind, :day, :text, :path, :raw, :body, :subject)

  # .miko/topics.json can't be read
  class Broken < StandardError; end

  module_function

  def fold(text) = text.unicode_normalize(:nfd).gsub(/\p{Mn}/, '').downcase

  # Notes that can be a home: not the chats, Miko's own page, what the owner skips, or another git repo inside this one.
  def pages(folder)
    skip = settings(folder)['skip']
    others = Dir.glob('**/', base: folder).select { |path| File.exist?(File.join(folder, path, '.git')) }
    Dir.glob('**/*.md', base: folder).reject do |path|
      File.fnmatch?(Fun::CHATS, File.basename(path)) || path.casecmp?('Miko Links.md') || skip.any? { |part| path.include?(part) } || path.start_with?(*others)
    end.sort
  end

  def read(folder, path) = Fun.readable(File.binread(File.join(folder, path)))

  # The owner's choices, which Miko only reads: names too common to be topics, task prefixes and paths to skip
  def settings(folder)
    empty = { 'quiet' => [], 'prefixes' => {}, 'skip' => [] }
    saved = Fun.load(folder, 'topics')
    return empty if saved == [] && !File.exist?(File.join(folder, '.miko/topics.json'))
    raise TypeError, 'it should be a group in {}' unless saved.is_a?(Hash)

    found = empty.merge(saved)
    wrong = empty.keys.find { |name| !found[name].is_a?(empty[name].class) }
    raise TypeError, "\"#{wrong}\" should be a #{wrong == 'prefixes' ? 'group in {}' : 'list in []'}" if wrong

    found
  rescue JSON::ParserError, TypeError => e
    raise Broken, "I can't read .miko/topics.json, so I'm not sorting: #{e.message[0, 200]}"
  end

  # Where the owner said notes go, and the words that went with it
  def memory(folder) = { 'answers' => {}, 'learned' => {} }.merge(Fun.load(folder, 'answers').to_h)

  def id(kind, day, text, copy = 0) = Digest::SHA1.hexdigest([kind, day, text, copy].join("\0"))[0, 10]

  # Without the empty lines around it
  def trim(bytes) = bytes.b.sub(/\A(?:[ \t]*\r?\n)+/n, '').rstrip

  # Everything still waiting in the chat files and the archived task files.
  def items(folder)
    seen = Hash.new(-1)
    build = lambda do |kind, day, text, *rest|
      Item.new(id(kind, day, text, seen[[kind, day, text]] += 1), id(kind, day, text), kind, day, text, *rest)
    end
    headers = Fun.headers(folder)
    chats = Dir.glob(Fun::CHATS, base: folder).sort.flat_map do |path|
      day = date(path[/\d{4}-\d\d-\d\d/], '%Y-%m-%d') or next []
      Fun.blocks(File.join(folder, path), headers).filter_map do |raw, body|
        text = Fun.readable(body).strip
        build.(:chat, day, text, path, raw, trim(body), text) unless text.empty?
      end
    end
    # Only archived files: the active one belongs to DoingCLI
    tasks = Dir.glob('doing/what_was_I_doing*_*.txt', base: folder).sort.flat_map do |path|
      File.binread(File.join(folder, path)).lines.filter_map do |raw|
        text = Fun.readable(raw).strip
        next unless text.include?('@done') && (match = text.match(TASK)) && (day = date(match[1][0, 8], '%d/%m/%y'))

        build.(:task, day, text, path, raw, raw.strip, match[2])
      end
    end
    chats + tasks
  end

  def date(text, format)
    Date.strptime(text.to_s, format)
  rescue Date::Error
    nil
  end

  # A file that can still grow today is left alone.
  def closed?(item, today)
    day = item.kind == :chat ? item.day : date(item.path[/_(\d{8})\.txt\z/, 1], '%Y%m%d')
    !day.nil? && day < today
  end

  # Names a note can be filed under: titles in the main folder and everything ever linked.
  # Names that differ only in capitals or accents are one topic, spelled like its note.
  def topics(folder)
    pages = pages(folder)
    titles = pages.map { |path| File.basename(path, '.md') }
    linked = pages.flat_map { |path| read(folder, path).gsub(ENTRY, '').scan(LINK).flatten.map(&:strip) }
    names = pages.zip(titles).filter_map { |path, title| title unless path.include?('/') }.sort + (linked & titles).sort + linked.sort
    names.reject do |name|
      name.size < 2 || name.match?(%r{\d{4}|/|\.(png|jpe?g|pdf|webp)\z}i) || name == 'Miko Links' || name.match?(INSTRUCTIONS)
    end.uniq { |name| fold(name) }.sort
  end

  # Singular and plural, without accents: "game" finds Games and "cafe" finds Café.
  def forms(topic)
    name = fold(topic)
    return [name] unless name.match?(/\A\p{L}{3,}\z/)
    return [name, name.chop] if name.size > 4 && name.end_with?('s') && !name.end_with?('ss')

    [name, "#{name}s"]
  end

  # Decides where a note goes.
  class Rules
    attr_reader :topics

    def initialize(topics, settings, memory)
      @topics = topics
      @prefixes = settings['prefixes']
      @answers, @learned = memory.values_at('answers', 'learned')
      @named = topics.reverse.to_h { |topic| [Sorter.fold(topic), topic] }
      quiet = settings['quiet'].map { |name| Sorter.fold(name.to_s) }
      @patterns = topics.reject { |topic| quiet.include?(Sorter.fold(topic)) }.to_h do |topic|
        forms = Sorter.forms(topic)
        [topic, [forms.min_by(&:size), /(?<![[:word:]])(?:#{forms.map { |form| Regexp.escape(form) }.join('|')})(?![[:word:]])/]]
      end
    end

    # The home first, then the topics to link. Empty when it stays: no topic, left by the owner,
    # or a chat note with several topics, where the owner picks the home.
    def for(item)
      found = matches(item)
      if @answers.key?(item.key)
        home = @answers[item.key]
        return home ? [home] | found : []
      end
      return [taught(Sorter.fold(item.text))].compact if found.empty?

      item.kind == :chat && found.size > 1 ? [] : found
    end

    # Every topic a note mentions: a task's prefix first, then the longest names
    def matches(item)
      text = Sorter.fold(item.subject.gsub(%r{https?://\S+}, ' '))
      found = @patterns.filter_map { |topic, (stem, pattern)| topic if text.include?(stem) && text.match?(pattern) }
      prefix = text[%r{\A\s*([[:word:]-]+):(?!//)}, 1] if item.kind == :task
      first = @prefixes[prefix] || @named[prefix] if prefix
      ([first] + found.sort_by { |topic| [-topic.size, topic] }).compact.uniq
    end

    def asked?(item) = @answers.key?(item.key)

    def name(typed) = @named[Sorter.fold(typed)]

    private

    # A word filed twice under one topic, and never under another, is enough
    def taught(text)
      Fun.words(text).filter_map { |word| @learned[word] }
         .select { |votes| votes.size == 1 && votes.values.first >= 2 }.flat_map(&:keys).tally.max_by(&:last)&.first
    end
  end

  def rules(folder) = Rules.new(topics(folder), settings(folder), memory(folder))

  # [[item, topics]] for what can move now
  def plan(folder, today = Date.today)
    rules = rules(folder)
    items(folder).select { |item| closed?(item, today) }.map { |item| [item, rules.for(item)] }.reject { |_, found| found.empty? }
  end

  # Writes the topics before touching the sources, so stopping halfway repeats work but loses nothing.
  # Returns the moves and the paths that changed.
  def run(folder, today = Date.today)
    moves = plan(folder, today)
    known = pages(folder).flat_map { |path| read(folder, path).scan(/^\^miko-(\h{10})\r?$/).flatten }.to_h { |id| [id, true] }
    homes = homes(folder)
    headers = Fun.headers(folder)
    # They come from files that are about to go
    Fun.remember_senders(folder, headers.keys) if moves.any?
    fresh = moves.reject { |item, _| known[item.id] }.group_by { |_, found| homes[found.first] || homes[Sorter.fold(found.first)] || "#{found.first}.md" }
    fresh.each do |path, entries|
      append(folder, path, entries.sort_by { |item, _| item.day }.map { |item, found| entry(item, found.drop(1)) }.join("\n".b))
    end
    sources = moves.map(&:first).group_by(&:path)
    sources.each { |path, gone| remove(folder, path, gone, headers) }
    [moves, fresh.keys | sources.keys | ['.miko/senders.json'].select { |path| moves.any? && File.exist?(File.join(folder, path)) }]
  end

  # Title => file, the way Obsidian follows a link: the exact title first, then any capitals. The main folder wins.
  # In subfolders a loose match only counts when there is just one.
  def homes(folder)
    paths = pages(folder).reject { |path| File.basename(path, '.md').match?(INSTRUCTIONS) }.sort_by { |path| -path.count('/') }
    title = ->(path) { File.basename(path, '.md') }
    alone = paths.group_by { |path| fold(title.(path)) }.select { |_, same| same.size == 1 }.transform_values(&:first)
    main = paths.reject { |path| path.include?('/') }.to_h { |path| [fold(title.(path)), path] }
    alone.merge(main, paths.to_h { |path| [title.(path), path] })
  end

  def entry(item, others)
    links = " · #{others.map { |topic| "[[#{topic}]]" }.join(' ')}" if others.any?
    "> #{item.day}#{links}\n\n".b + item.body + "\n\n^miko-#{item.id}\n".b
  end

  # Goes after the last entry, or at the end under its own heading. Bytes that were there stay as they were.
  def append(folder, path, entries)
    full = File.join(folder, path)
    old = File.exist?(full) ? File.binread(full) : ''.b
    last = old.rindex(/^\^miko-\h{10}\r?$/n)
    if last
      cut = last + '^miko-'.size + 10
      write(folder, path, "#{old[0...cut]}\n\n".b + entries.b.chomp + (old[cut..].empty? ? "\n".b : old[cut..]))
    else
      gap = old.empty? ? '' : old.end_with?("\n") ? "\n" : "\n\n"
      write(folder, path, old + "#{gap}#{HEADING}\n\n#{entries}".b)
    end
  end

  def remove(folder, path, gone, headers)
    raws = gone.map(&:raw).tally
    full = File.join(folder, path)
    parts = gone.first.kind == :chat ? Fun.blocks(full, headers).map(&:first) : File.binread(full).lines
    left = parts.reject { |raw| raws.fetch(raw, 0).positive? && raws[raw] -= 1 }.join
    left.strip.empty? ? File.delete(full) : write(folder, path, left)
  end

  def write(folder, path, content)
    full = File.join(folder, path)
    full = File.realpath(full) if File.exist?(full)
    FileUtils.mkdir_p(File.join(folder, '.miko'))
    draft = File.join(folder, '.miko', 'draft.tmp')
    File.binwrite(draft, content)
    # Miko runs as root in docker, and the notes should stay the owner's
    old = File.exist?(full)
    like = File.stat(old ? full : folder)
    File.chmod(like.mode & (old ? 0o777 : 0o666), draft)
    File.chown(like.uid, like.gid, draft) if Process.uid.zero?
    File.rename(draft, full)
  end

  # What waits for the owner's answer, newest first
  def unsorted(folder)
    rules = rules(folder)
    items(folder).reject { |item| rules.asked?(item) || rules.for(item).any? }.sort_by.with_index { |item, i| [item.day, i] }.reverse
  end

  # The note just saved to this file, when the owner has to say where it goes
  def waiting(folder, path, text)
    item = items(folder).reverse.find { |one| one.path == File.basename(path) && one.text == text.strip } or return
    rules = rules(folder)
    item unless rules.asked?(item) || rules.for(item).any?
  end

  # What to offer for a note: the topics it mentions, or else the likeliest ones
  def choices(folder, item)
    found = rules(folder).matches(item)
    found.empty? ? guesses(folder, item.subject) : found.first(12)
  end

  # The likeliest topics for a note no rule could place: words learned from answers, then likeness to each page.
  def guesses(folder, text, count = 5)
    learned = memory(folder)['learned']
    votes = Fun.words(fold(text)).flat_map { |word| learned.fetch(word, {}).to_a }.group_by(&:first).transform_values { |pairs| pairs.sum(&:last) }
    root = pages(folder).reject { |path| path.include?('/') }
    names = root.map { |path| File.basename(path, '.md') } & topics(folder)
    weights, = Fun.vectors(names.map { |name| "#{name} #{name} #{fold(read(folder, "#{name}.md")[0, 20_000])}" } << fold(text))
    mine = weights.pop
    close = names.zip(weights.map { |vector| Fun.likeness(mine, vector) }).to_h
    (votes.keys | names).select { |name| votes[name] || close[name].positive? }
                        .max_by(count) { |name| votes.fetch(name, 0) + close.fetch(name, 0) }
  end

  def find(folder, key) = items(folder).find { |item| item.key == key }

  def answered(folder, key) = memory(folder)['answers'][key]

  # Remembers where a note belongs (nil: leave it) and which words went with it. False when it already has an answer.
  def answer(folder, key, topic)
    item = find(folder, key)
    saved = memory(folder)
    return false if item.nil? || saved['answers'].key?(key)

    saved['answers'][key] = topic
    vote(saved['learned'], item.subject, topic, 1) if topic
    Fun.store(folder, 'answers', saved)
    true
  end

  # Takes an answer back, with what it taught. Returns the note, or nil when it has moved already.
  def undo(folder, key)
    item = find(folder, key)
    saved = memory(folder)
    return unless item && saved['answers'].key?(key)

    topic = saved['answers'].delete(key)
    vote(saved['learned'], item.subject, topic, -1) if topic
    Fun.store(folder, 'answers', saved)
    item
  end

  def vote(learned, text, topic, change)
    Fun.words(fold(text)).uniq.each do |word|
      votes = learned[word] ||= {}
      votes[topic] = votes.fetch(topic, 0) + change
      votes.delete(topic) unless votes[topic].positive?
      learned.delete(word) if votes.empty?
    end
  end

  # After an edit in Telegram: a note that already moved is changed where it is now, and an answer stays with its note.
  # True when the moved note was changed.
  def edited(folder, day, old, new)
    was, now = [old, new].map { |text| id(:chat, day, text.strip) }
    saved = memory(folder)
    if saved['answers'].key?(was)
      topic = saved['answers'][now] = saved['answers'].delete(was)
      [[old, -1], [new, 1]].each { |text, change| vote(saved['learned'], text, topic, change) } if topic
      Fun.store(folder, 'answers', saved)
    end
    lines = ("\n\n".b + trim(old) + "\n\n^miko-#{was}".b).split(/\r?\n/n, -1)
    before = Regexp.new(lines.map { |line| Regexp.escape(line) }.join('\r?\n'), Regexp::NOENCODING)
    path = pages(folder).find { |page| File.binread(File.join(folder, page)).match?(before) } or return false
    content = File.binread(File.join(folder, path)).sub(before) { "\n\n".b + trim(new) + "\n\n^miko-#{now}".b }
    write(folder, path, content)
    true
  end

  # [name, whether it exists], whatever the accents or capitals. Nil when it can't be the name of a note.
  def topic_named(folder, typed)
    typed = typed.strip
    return if typed.size < 2 || typed.size > 60 || typed.match?(BAD_NAME)

    home = homes(folder)[fold(typed)]
    name = rules(folder).name(typed) || (File.basename(home, '.md') if home)
    [name || typed, !name.nil?] unless name.nil? && typed.match?(INSTRUCTIONS)
  end
end

if $PROGRAM_NAME == __FILE__
  folder = ARGV.first or abort 'Usage: ruby sorter.rb FOLDER [--preview]'
  preview = ARGV.include?('--preview')
  moves = preview ? Sorter.plan(folder) : Sorter.run(folder).first
  puts "#{moves.size} notes #{preview ? 'would move' : 'moved'}, #{Sorter.items(folder).size - (preview ? moves.size : 0)} stay"
  moves.map { |_, found| found.first }.tally.sort_by { |topic, n| [-n, topic] }.each { |topic, n| puts "#{n.to_s.rjust(5)}  #{topic}" }
end
