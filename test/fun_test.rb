# Run inside the image: docker run --rm -v "$PWD/test:/app/test" IMAGE ruby test/fun_test.rb
require 'minitest/autorun'
require 'minitest/mock'
require 'tmpdir'
require_relative '../fun'

class FunTest < Minitest::Test
  TODAY = Date.new(2026, 12, 29)

  def setup = @dir = Dir.mktmpdir
  def teardown = FileUtils.rm_rf(@dir)

  def test_notes_are_read_with_their_day
    File.write(File.join(@dir, 'chat-2026-01-02.md'), "> Me:\none\n\n> Me:\ntwo\nlines\n\n")
    assert_equal [[Date.new(2026, 1, 2), 'one'], [Date.new(2026, 1, 2), "two\nlines"]], Fun.notes(@dir).map(&:to_a)
  end

  def test_echo_finds_the_related_note_from_another_day
    past = filler + [note('Libro de abuela, hack tools', 100)]
    assert_equal 'Libro de abuela, hack tools', Fun.echo('Darle link libro a abuela', past, TODAY).text
    assert_nil Fun.echo('Completely unrelated sentence', past, TODAY)
    assert_nil Fun.echo('Darle link libro a abuela', filler + [note('Libro de abuela, hack tools', 0)], TODAY)
    assert_nil Fun.echo('Hi', [], TODAY)
  end

  def test_shopping_lines
    { "- Lavar\n- Comprar Ticket de vuelta\n- Comer" => ['Ticket de vuelta'],
      "Comprar:\n\n- Barras\n- Cosplay de Teto" => ['Barras', 'Cosplay de Teto'],
      '🎤 Comprar pan, leche y huevos.' => %w[pan leche huevos],
      'comprar tickets para bby y yo' => ['tickets para bby y yo'],
      '- Bby azulito comprar' => ['Bby azulito'],
      "Comprar:\n- Pan\n- Leche\n\nLlamar a la uni" => %w[Pan Leche],
      'hay que comprar' => [], 'We buy at best price' => [] }.each { |text, items| assert_equal items, Fun.shopping(text), text }
  end

  def test_shopping_list_skips_what_is_already_waiting
    assert_equal %w[Pan Leche], Fun.add_shopping(@dir, %w[Pan Leche], TODAY)
    assert_empty Fun.add_shopping(@dir, ['pan'], TODAY)
    Fun.tick(@dir, 1)
    assert_equal ['pan'], Fun.add_shopping(@dir, ['pan'], TODAY)
    assert_equal [1, 2, 3], Fun.load(@dir, 'shopping').map { |entry| entry['id'] }
  end

  def test_shelves_group_by_words_and_lose_no_link
    links = ['Rust compiler guide', 'Rust compiler tricks', 'Pizza dough recipe', 'Pizza dough oven', 'Lonely', nil]
            .each_with_index.map { |title, i| { 'url' => "https://x/#{i}", 'title' => title }.compact }
    shelves = Fun.shelves(links)
    assert_equal [[0, 1], [2, 3], [4], [5]], shelves.map { |_, group| group.map { |link| links.index(link) }.sort }.sort
    assert_equal ['On their own', 'No title'], shelves.last(2).map(&:first)
    assert_empty Fun.shelves([])
  end

  def test_page_title_and_description
    html = %(<title>Plain</title><meta property="og:title" content="It's &amp; more"><meta content="About it" name="description">)
    assert_equal({ 'title' => "It's & more", 'about' => 'About it' }, Fun.read_page(html.dup))
    assert_nil Fun.read_page(+'<p>no title</p>')
    assert_nil Fun.preview('file:///etc/passwd')
    assert_equal ['https://a.b/c'], Fun.links_in('see https://a.b/c. and (https://a.b/c)')
  end

  def test_a_page_cannot_write_into_the_notes
    Fun.store(@dir, 'links', [{ 'url' => 'https://x/1', 'title' => Fun.read_page(+"<title>a\n\n# Fake [x](y) &lt;script&gt;</title>")['title'] }])
    Fun.write_shelves(@dir)
    page = File.read(File.join(@dir, 'Miko Links.md'))
    assert_includes page, '- [a # Fake x(y) &lt;script&gt;](https://x/1)'
    refute_match(/^# Fake/, page)
    %w[127.0.0.1 10.1.2.3 192.168.1.1 100.100.1.1 ::1 ::ffff:127.0.0.1 localhost].each { |host| refute Fun.public?(host), host }
    assert Fun.public?('1.1.1.1')
  end

  def test_slow_links_are_looked_up_together
    slow = ->(_) { sleep 0.3 and { 'title' => 'Page' } }
    started = Time.now
    Fun.stub(:preview, slow) { assert_equal 25, Fun.shelve(@dir, (1..25).map { |i| "https://x/#{i}" }).size }
    assert_operator Time.now - started, :<, 2
    assert_equal 25, Fun.load(@dir, 'links').size
  end

  def test_recap
    recap = Fun.recap(Array.new(5) { |i| note("piano practice #{i}", 10 + i) } + Array.new(3) { |i| note('minecraft server', i) }, TODAY)
    assert_includes Fun.recap([note('solo', 0)], TODAY), '1 note on 1 day'
    assert_includes recap, '3 notes on 3 days'
    assert_match(/New obsession: (server|minecraft)/, recap)
    assert_match(/Not a word about: (piano|practice) \(5 notes/, recap)
    assert_equal 'No notes this week. Did you forget me?', Fun.recap([], TODAY)
  end

  def test_gacha_and_moods
    assert_nil Fun.gacha([])
    assert_match(/Common|Rare|Epic|LEGENDARY/, Fun.gacha(filler))
    week = Array.new(7) { |i| note("note #{i}", i) }
    assert_equal '7 days in a row! 🔥', Fun.mood('hey', week, Time.new(2026, 12, 29, 15))
    assert(20.times.any? { Fun.mood('teto!', week.drop(1), Time.new(2026, 12, 29, 15)).start_with?('kawaii') })
  end

  private

  def note(text, days_ago) = Fun::Note.new(TODAY - days_ago, text)

  def filler
    %w[apple river engine purple guitar window planet coffee].permutation(3).first(40).map { |three| note(three.join(' '), 50) }
  end
end
