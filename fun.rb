require 'cgi'
require 'date'
require 'ipaddr'
require 'json'
require 'net/http'
require 'timeout'

# The playful side of Miko: compares notes by the words they share. No model, so some matches are silly.
module Fun
  STOP = %w[
    the and for with you your this that are from was were have has out into can will all any more some which there what
    how not but use using only just like also these other them their they when one make here now who about get after
    before first want than different don does made very much way its been then see should would could her his him she
    too even because need thing really something i'm it's don't that's can't you're i'll going got let still
    why our every own most both each many lot lots able since while such same through again never always everything
    everyone nothing someone maybe yes yet though where those being doing done makes making made take look looks kind
    his him has had did does can cannot could may might must shall actually literally basically next last day days today
    week time times well good great better best new old right back see say said says know think gonna wanna
    que para con los las una por pero esta como del mas más muy este eso todo hay tiene ser son sus porque cuando ella
    uno donde fue solo hacer ese esa eso esos estos nos les desde hasta sin sobre entre muy bien así asi sea está hoy ya voy van
  ].to_h { |word| [word, true] }.freeze
  URL = %r{https?://[^\s<>()\[\]"]+}
  HOUR_MOODS = { 0..5 => ['why are you awake', 'zzz... eto... noted', 'the moon says hi'],
                 6..10 => ['ohayo', 'mmm... coffee first', 'good morning'] }.freeze
  TOPIC_MOODS = {
    /\b(trad(e|es|ing|er)|money|dinero|ticker|futur[eo]s|nq|candles?)\b/i => ['stonks', 'to the moon', 'risk management, ne?'],
    /\b(teto|miku|anime|manga|touhou|cosplay)\b/i => ['kawaii', 'you have good taste', 'uwu'],
    /\b(games?|minecraft|isaac|jugar|juegos?|play)\b/i => ['player 2 ready', 'one more run', 'insert coin'],
    /\b(claude|llms?|opus|astra|models?)\b/i => ['no model in here, just me', 'beep boop', 'I am smaller but cuter'],
    /\b(comer|comida|pizza|pan|cena|hambre)\b/i => ['now I am hungry', 'itadakimasu', 'save me some']
  }.freeze
  PLAIN_MOODS = ['mmm', 'eto', 'well', "that's", 'emm', 'you see'].freeze
  RARITIES = [[0.50, '⚪ Common'], [0.80, '🔵 Rare'], [0.95, '🟣 Epic'], [1.01, '🟡 LEGENDARY']].freeze

  # Places a link may not lead to: this machine and the networks around it
  PRIVATE = %w[0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16
               ::/127 fc00::/7 fe80::/10].map { |range| IPAddr.new(range) }.freeze

  Note = Struct.new(:day, :text)

  # A note the sorter moved: its day, links to other topics, the text and an id
  ENTRY = /^> (\d{4}-\d\d-\d\d)(?: [^\n]*\[\[[^\n]*)?\r?\n\r?\n(.*?)\r?\n\r?\n\^miko-\h{10}\r?$/m

  module_function

  CHATS = 'chat-????-??-??.md'

  # The lines that start a note: the first of each chat file and every name Miko saved under.
  # A quoted "> Someone:" inside a note isn't taken for one.
  def headers(folder)
    first = Dir[File.join(folder, CHATS)].filter_map { |path| File.open(path, 'rb', &:gets)&.chomp }.grep(/\A> .*:\z/n)
    (first + senders(folder).map(&:b)).to_h { |line| [line, true] }
  end

  # An unreadable list only means that names are learned again
  def senders(folder)
    Array(load(folder, 'senders')).grep(String)
  rescue JSON::ParserError
    []
  end

  def remember_senders(folder, headers)
    known = senders(folder)
    fresh = headers.map { |line| readable(line) } - known
    store(folder, 'senders', known + fresh) if fresh.any?
  end

  # The notes of a chat file as [raw bytes, bytes of the text], in order
  def blocks(path, headers)
    File.binread(path).lines.slice_before { |line| headers[line.chomp] }.map do |lines|
      [lines.join, headers[lines.first.chomp] ? lines.drop(1).join : ''.b]
    end
  end

  def readable(bytes) = bytes.dup.force_encoding('UTF-8').scrub

  # Chat notes, both the ones still in a chat file and the ones the sorter moved. Moved tasks have a ║ and are left out.
  def notes(folder)
    headers = headers(folder)
    waiting = Dir[File.join(folder, CHATS)].sort.flat_map do |path|
      day = path[/\d{4}-\d\d-\d\d/] or next []
      blocks(path, headers).map { |_, text| readable(text).strip }.reject(&:empty?).map { |text| Note.new(Date.parse(day), text) }
    end
    moved = Dir[File.join(folder, '**/*.md')].flat_map do |path|
      File.read(path, encoding: 'UTF-8').scrub.scan(ENTRY).reject { |_, text| text.match?(/\A[\d\/]{8} [\d:]{8} ║/) }
          .map { |day, text| Note.new(Date.parse(day), text) }
    end
    (moved + waiting).sort_by.with_index { |note, i| [note.day, i] }
  end

  def words(text)
    text.gsub(URL, ' ').downcase.scan(/[[:alnum:]']{3,}/).reject { |word| STOP[word] || word.match?(/\A[\d']+\z/) }
        .map { |word| word.end_with?('s') && !word.end_with?('ss', 'us') ? word.chomp('s') : word }
  end

  # Words weighted by how rare they are across all texts (TF-IDF), each text scaled to length 1.
  def vectors(texts)
    counts = texts.map { |text| words(text).tally }
    seen = counts.flat_map(&:keys).tally
    weights = counts.map do |count|
      vector = count.to_h { |word, n| [word, [2, Math.sqrt(n)].min * (0.1 + Math.log((texts.size + 1.0) / (seen[word] + 1)))] }
      size = Math.sqrt(vector.values.sum { |x| x * x })
      size.zero? ? {} : vector.transform_values { |x| x / size }
    end
    [weights, seen]
  end

  def likeness(one, other) = one.sum { |word, x| x * other.fetch(word, 0) }

  # The older note closest to this one, or nil when nothing is close enough.
  def echo(text, history, today = Date.today)
    past = history.select { |note| note.day < today }
    weights, seen = vectors(past.map(&:text) << text)
    mine = weights.pop
    return if mine.size < 3

    best = past.zip(weights).max_by { |_, vector| likeness(mine, vector) }
    return unless best

    shared = mine.keys & best[1].keys
    close = likeness(mine, best[1])
    enough = shared.size >= 2 ? close >= 0.3 : close >= 0.4 && shared.any? && seen[shared.first] <= 5
    best[0] if enough
  end

  def shorten(text, limit = 200)
    line = text.split.join(' ')
    line.size > limit ? "#{line[0, limit].rstrip}…" : line
  end

  def count(number, thing) = "#{number} #{thing}#{'s' unless number == 1}"

  def gacha(history, random = Random)
    weights, seen = vectors(history.map(&:text))
    scored = history.zip(weights).select { |_, vector| vector.size >= 3 }
                    .sort_by { |_, vector| vector.keys.sum { |word| 1.0 / seen[word] } / vector.size }
    return if scored.empty?

    place = random.rand(scored.size)
    note = scored[place][0]
    rarity = RARITIES.find { |limit, _| place.to_f / scored.size < limit }[1]
    "#{rarity}\n#{note.day}\n\n#{shorten(note.text, 1000)}"
  end

  # In how many notes each word appears
  def spread(notes) = notes.flat_map { |note| words(note.text).uniq }.tally

  def recap(history, today = Date.today)
    week = history.select { |note| note.day > today - 7 }
    return 'No notes this week. Did you forget me?' if week.empty?

    month = history.select { |note| (today - 35...today - 6).cover?(note.day) }
    now, before, ever = [week, month, history].map { |notes| spread(notes) }
    rate = ->(word) { now[word] / 7.0 - before.fetch(word, 0) / 28.0 }
    top = now.select { |_, n| n > 1 }.keys.max_by(5) { |word| now[word] * Math.log((history.size + 1.0) / ever[word]) }
    fresh = now.select { |_, n| n > 2 }.keys.reject { |word| top.first == word }.max_by { |word| rate.(word) }
    dropped = before.select { |word, n| n > 3 && !now[word] }.max_by { |_, n| n }&.first
    [
      "📔 Your week: #{count(week.size, 'note')} on #{count(week.map(&:day).uniq.size, 'day')}",
      ("Mostly about: #{top.join(', ')}" if top.any?),
      ("New obsession: #{fresh}" if fresh && rate.(fresh).positive?),
      ("Not a word about: #{dropped} (#{before[dropped]} notes in the month before)" if dropped)
    ].compact.join("\n")
  end

  def mood(text, history, now = Time.now, random = Random)
    days = history.map(&:day).to_h { |day| [day, true] }
    streak = (0..).find { |back| !days[now.to_date - back] }
    return "#{streak} days in a row! 🔥" if (streak % 7).zero? && streak.positive? && history.count { |note| note.day == now.to_date } == 1

    pool = TOPIC_MOODS.find { |pattern, _| text.match?(pattern) }&.last ||
           HOUR_MOODS.find { |hours, _| hours.cover?(now.hour) }&.last || PLAIN_MOODS
    pool = PLAIN_MOODS if random.rand(3).zero? # not the same joke every time
    "#{pool.sample(random: random)}..."
  end

  # Things after "comprar" on a line, or the list under a "Comprar:" line.
  def shopping(text)
    listing = nil
    text.lines.map(&:strip).flat_map do |raw|
      line = raw.sub(/\A[-*•🎤]\s*/, '')
      if (match = line.match(/\Acomprar\b[:\s]*(.*)/i))
        listing = match[1].empty? ? :start : nil
        items(match[1])
      elsif (match = raw.match(/\A[-*•]\s*(.+?)\s+comprar\z/i)) then [match[1]]
      elsif line.empty? # a gap after the title is fine, a gap after things ends the list
        listing = nil if listing == :things
        []
      elsif listing
        listing = :things
        items(line)
      else []
      end
    end.map { |item| item.sub(/[.\s]+\z/, '') }.reject(&:empty?)
  end

  # "pan, leche y huevos" is three things, "tickets para ti y yo" is one
  def items(line) = line.split(line.include?(',') ? /\s*,\s*|\s+(?:y|and)\s+/ : /\z/)

  # Miko's own lists live in the notes repo, so they are synced with everything else.
  def load(folder, name)
    JSON.parse(File.read(File.join(folder, '.miko', "#{name}.json")))
  rescue Errno::ENOENT
    []
  end

  def store(folder, name, data)
    path = File.join(folder, '.miko', "#{name}.json")
    Dir.mkdir(File.dirname(path)) unless Dir.exist?(File.dirname(path))
    File.write("#{path}.tmp", JSON.pretty_generate(data))
    File.rename("#{path}.tmp", path)
    data
  end

  # Adds what isn't waiting on the list already and returns it.
  def add_shopping(folder, things, today = Date.today)
    list = load(folder, 'shopping')
    open = list.reject { |entry| entry['done'] }.map { |entry| entry['item'].downcase }
    added = things.uniq(&:downcase).reject { |item| open.include?(item.downcase) }
    first = list.map { |entry| entry['id'] }.max.to_i + 1
    store(folder, 'shopping', list + added.each_with_index.map { |item, i| { 'id' => first + i, 'item' => item, 'day' => today.to_s } }) if added.any?
    added
  end

  def tick(folder, id)
    list = load(folder, 'shopping')
    list.each { |entry| entry['done'] = !entry['done'] if entry['id'] == id }
    store(folder, 'shopping', list)
  end

  def links_in(text) = text.scan(URL).map { |url| url.sub(/[.,;:!?]+\z/, '') }.uniq

  # Looks up links that aren't on the shelf yet and rewrites the page in the notes.
  def shelve(folder, urls, today = Date.today)
    links = load(folder, 'links')
    fresh = urls.uniq - links.map { |link| link['url'] }
    return [] if fresh.empty?

    # All at once, so a message full of slow links holds Miko up for seconds, not minutes
    pages = fresh.first(20).map { |url| Thread.new { look_up(url) } }.map(&:value)
    added = fresh.zip(pages).map { |url, page| { 'url' => url, 'day' => today.to_s }.merge(page || {}) }
    store(folder, 'links', links + added)
    write_shelves(folder)
    added
  end

  def look_up(url)
    Timeout.timeout(15) { preview(url) } || {}
  rescue Timeout::Error
    {}
  end

  def write_shelves(folder)
    page = shelves(load(folder, 'links')).map do |name, links|
      "## #{name} (#{links.size})\n\n" + links.map { |link| "- [#{CGI.escapeHTML((link['title'] || link['url']).gsub(/[\[\]\\`]/, ''))}](#{link['url']})\n" }.join
    end
    File.write(File.join(folder, 'Miko Links.md'), "# Miko Links\n\n#{page.join("\n")}")
  end

  def links_reply(folder, query)
    links = load(folder, 'links')
    return 'No links yet. Send me some!' if links.empty?

    if query.empty?
      groups = shelves(links).map { |name, group| "#{name} (#{group.size})" }
      return "🔗 #{count(links.size, 'link')}\n\n#{groups.first(30).join("\n")}\n\nSearch with /links word, or open Miko Links.md"
    end
    wanted = query.downcase.split
    found = links.select { |link| wanted.all? { |word| link.values_at('title', 'about', 'url').join(' ').downcase.include?(word) } }
    return "Nothing about #{query}" if found.empty?

    found.last(15).reverse.map { |link| "#{link['title'] || 'No title'}\n#{link['url']}" }.join("\n\n")
  end

  # Title and description of a page, or nil when the site won't say.
  def preview(url, hops = 5)
    uri = URI(url)
    return unless uri.is_a?(URI::HTTP) && public?(uri.hostname)

    body = +''
    response = nil
    # Leaving through throw closes the connection, so a huge file is never downloaded
    catch(:enough) do
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 8, read_timeout: 8) do |http|
        http.request_get(uri.request_uri, 'User-Agent' => 'Mozilla/5.0 (compatible; LinkPreview/1.0)') do |reply|
          response = reply
          throw :enough unless reply.is_a?(Net::HTTPSuccess) && reply.content_type.to_s.include?('html')
          reply.read_body { |chunk| throw :enough if (body << chunk).bytesize > 2_000_000 }
        end
      end
    end
    if response.is_a?(Net::HTTPRedirection)
      return hops.positive? ? preview(URI.join(url, response['location']).to_s, hops - 1) : nil
    end
    # Reddit hides its titles from bots, but the address spells them out
    if uri.host.match?(/(\A|\.)reddit\.com\z/i) && (post = uri.path.match(%r{\A/r/([^/]+)/comments/[^/]+/([^/]+)}))
      return { 'title' => shorten("#{CGI.unescape(post[2]).scrub.tr('_', ' ')} (r/#{post[1]})"), 'about' => '' }
    end
    read_page(body)
  rescue StandardError
    nil
  end

  def public?(host)
    addresses = Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map { |info| IPAddr.new(info.ip_address.split('%').first).native }
    addresses.none? { |address| PRIVATE.any? { |range| range.include?(address) } }
  end

  def read_page(body)
    html = body.force_encoding('UTF-8').scrub
    metas = html.scan(/<meta\s[^>]*>/i).to_h do |tag|
      [tag[/(?:property|name)=["']([^"']+)/i, 1].to_s.downcase, tag[/content="([^"]*)"/i, 1] || tag[/content='([^']*)'/i, 1]]
    end
    title = metas['og:title'] || html[%r{<title[^>]*>(.*?)</title>}mi, 1]
    return if title.to_s.strip.empty?

    about = metas['og:description'] || metas['description'] || ''
    title = CGI.unescapeHTML(title).sub(/\AGitHub - /, '')
    { 'title' => shorten(title), 'about' => shorten(CGI.unescapeHTML(about), 400) }
  end

  # Average-link clustering, as in the mod library: join the two closest groups until none are close.
  def shelves(links, close = 0.14)
    known = links.select { |link| link['title'] }
    weights, = vectors(known.map { |link| "#{"#{link['title']} " * 3}#{link['about']}".gsub(/\b(github|google|reddit|youtube|main)\b/i, '') })
    groups = known.each_index.to_h { |i| [i, [i]] }
    # Only pairs that share a word are kept: c => { neighbour => summed likeness }
    near = known.each_index.to_h do |i|
      [i, known.each_index.reject { |j| i == j }.to_h { |j| [j, likeness(weights[i], weights[j])] }.reject { |_, x| x.zero? }]
    end
    closest = lambda do |a|
      b, sum = near[a].max_by { |c, x| x / groups[c].size }
      b ? [sum / (groups[a].size * groups[b].size), a, b] : [0, a, a]
    end
    best = groups.keys.to_h { |a| [a, closest.(a)] }
    while (score, a, b = best.values.max_by(&:first)) && score >= close
      groups[a] += groups.delete(b)
      best.delete(b)
      near.delete(b).each do |c, x|
        near[c].delete(b)
        near[a][c] = near[c][a] = near[a].fetch(c, 0) + x unless c == a
      end
      near[a].delete(b)
      [a, *near[a].keys, *best.select { |_, (_, _, other)| other == b }.keys].uniq.each { |c| best[c] = closest.(c) }
    end
    groups = groups.values
    named = groups.select { |group| group.size > 1 }.sort_by { |group| -group.size }.map do |group|
      titles = group.flat_map { |i| words(known[i]['title']).uniq }.tally
      total = group.flat_map { |i| weights[i].to_a }.each_with_object(Hash.new(0)) { |(word, x), sum| sum[word] += x }
      name = total.keys.max_by(2) { |word| [titles.fetch(word, 0), total[word]] }.map(&:capitalize).join(' · ')
      [name, group.map { |i| known[i] }]
    end
    alone = groups.select { |group| group.size == 1 }.map { |(i)| known[i] }
    named << ['On their own', alone] if alone.any?
    unknown = links.reject { |link| link['title'] }
    named << ['No title', unknown] if unknown.any?
    named
  end
end
