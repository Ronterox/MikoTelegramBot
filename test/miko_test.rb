# Run inside the image: docker run --rm -v "$PWD/test:/app/test" IMAGE ruby test/miko_test.rb
require 'minitest/autorun'
require 'tmpdir'
require_relative '../miko'

%w[AUTHOR COMMITTER].each { |who| ENV.update("GIT_#{who}_NAME" => 'Test', "GIT_#{who}_EMAIL" => 'test@example.com') }

class MikoTest < Minitest::Test
  DAY = Time.new(2026, 1, 2)

  def setup
    @dir = Dir.mktmpdir
    @remote = File.join(@dir, 'remote.git')
    @notes = File.join(@dir, 'notes')
    git(@dir, 'init', '-q', '--bare', '-b', 'master', @remote)
    git(@dir, 'clone', '-q', @remote, @notes)
    commit_and_push(@notes, 'first.md', "one\n")
  end

  def teardown = FileUtils.rm_rf(@dir)

  def test_notes_from_two_places_on_the_same_day_are_both_kept
    laptop = File.join(@dir, 'laptop')
    Miko.save_note(@notes, 'morning', DAY)
    assert Miko.sync(@notes, DAY)
    git(@dir, 'clone', '-q', @remote, laptop)
    Miko.save_note(laptop, 'from the laptop', DAY)
    git(laptop, 'commit', '-qam', 'laptop')
    git(laptop, 'push', '-q')
    Miko.save_note(@notes, 'from the phone', DAY)

    assert Miko.sync(@notes, DAY)
    notes = File.read(File.join(@notes, 'chat-2026-01-02.md'))
    assert_equal ['from the laptop', 'from the phone', 'morning'], notes.split("\n").reject(&:empty?).sort
  end

  def test_a_real_conflict_loses_nothing_and_leaves_the_repo_usable
    laptop = File.join(@dir, 'laptop')
    git(@dir, 'clone', '-q', @remote, laptop)
    commit_and_push(laptop, 'first.md', "theirs\n")
    File.write(File.join(@notes, 'first.md'), "ours\n")
    Miko.save_note(@notes, 'keep me', DAY)

    refute Miko.sync(@notes, DAY)
    assert_equal "keep me\n\n", File.read(File.join(@notes, 'chat-2026-01-02.md'))
    assert_equal "ours\n", File.read(File.join(@notes, 'first.md'))
    assert_equal "## master...origin/master [ahead 1, behind 1]\n", git(@notes, 'status', '-sb')
  end

  def test_miko_wins_in_its_own_files_even_when_deleted_elsewhere
    own = ['Miko Links.md', '.miko/links.json']
    Dir.mkdir(File.join(@notes, '.miko'))
    write = ->(dir, text) { own.each { |name| File.write(File.join(dir, name), text) } }
    write.(@notes, "old\n")
    assert Miko.sync(@notes, DAY)
    laptop = File.join(@dir, 'laptop')
    git(@dir, 'clone', '-q', @remote, laptop)
    { 'edited' => -> { write.(laptop, "laptop\n") }, 'deleted' => -> { git(laptop, 'rm', '-q', *own) } }.each do |what, change|
      change.call
      git(laptop, 'commit', '-qam', what)
      git(laptop, 'push', '-q')
      write.(@notes, "miko #{what}\n")
      Miko.save_note(@notes, what, DAY)
      assert Miko.sync(@notes, DAY), what
      own.each { |name| assert_equal "miko #{what}\n", File.read(File.join(@notes, name)) }
      git(laptop, 'pull', '-q')
    end
    assert_equal "edited\n\ndeleted\n\n", File.read(File.join(laptop, 'chat-2026-01-02.md'))
  end

  def test_sync_leaves_an_unfinished_rebase_alone
    git(@notes, 'checkout', '-q', '--detach')
    before = git(@notes, 'rev-parse', 'HEAD')
    Miko.save_note(@notes, 'keep me', DAY)
    refute Miko.sync(@notes, DAY)
    assert_equal before, git(@notes, 'rev-parse', 'HEAD')
    assert_equal "keep me\n\n", File.read(File.join(@notes, 'chat-2026-01-02.md'))
  end

  def test_sync_reports_failure_then_catches_up
    git(@notes, 'remote', 'set-url', 'origin', '/nowhere')
    Miko.save_note(@notes, 'offline')
    refute Miko.sync(@notes)
    git(@notes, 'remote', 'set-url', 'origin', @remote)
    Miko.save_note(@notes, 'online')
    assert Miko.sync(@notes)
    assert_equal git(@notes, 'rev-parse', 'HEAD'), git(@remote, 'rev-parse', 'master')
  end

  def test_an_edited_note_is_replaced_in_place
    path = Miko.save_note(@notes, 'tpyo', DAY)
    Miko.save_note(@notes, 'next', DAY)
    assert Miko.replace_note(path, 'tpyo', 'typo')
    assert_equal "typo\n\nnext\n\n", File.read(path)
    refute Miko.replace_note(path, 'gone', 'x')
  end

  def test_anx_text_never_reaches_a_shell
    assert_equal 'anx is not installed where I live', Miko.anx('anx;echo leaked')
    bin = File.join(@dir, 'bin')
    Dir.mkdir(bin)
    File.write(File.join(bin, 'anx'), "#!/bin/sh\nprintf '%s|' \"$@\"", perm: 0o755)
    path = ENV['PATH']
    ENV['PATH'] = "#{bin}:#{path}"
    assert_equal 'now|a;|touch|x|$(id)|', Miko.anx('Anx now a; touch x $(id)')
    assert_equal ';echo|leaked|', Miko.anx('anx;echo leaked')
    assert_equal "don't|", Miko.anx("anx don't")
  ensure
    ENV['PATH'] = path if path
  end

  def test_tokens_are_redacted
    assert_equal 'https://x/bot<token>/getMe', Miko.redact("https://x/bot123456789:#{'Ab-_9' * 7}/getMe")
  end

  def test_split_keeps_everything
    text = "ñ\n" * 5000
    parts = Miko.split(text)
    assert_equal text, parts.join
    assert(parts.all? { |part| part.size <= Miko::MESSAGE_LIMIT })
  end

  private

  def git(dir, *args)
    out, status = Open3.capture2e('git', *args, chdir: dir)
    raise out unless status.success?

    out
  end

  def commit_and_push(dir, file, content)
    File.write(File.join(dir, file), content)
    git(dir, 'add', '.')
    git(dir, 'commit', '-qm', file)
    git(dir, 'push', '-q', 'origin', 'HEAD:master')
    git(dir, 'branch', '-q', '--set-upstream-to=origin/master')
  end
end
