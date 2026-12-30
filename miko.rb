require 'net/http'
require 'open3'
require 'shellwords'
require 'tempfile'

# What Miko does with a message, apart from talking to Telegram.
module Miko
  MODELS_DIR = ENV.fetch('ASR_MODELS', '/opt/tinyasr')
  LANGUAGES = ENV.fetch('ASR_LANGS', 'en,es')
  MESSAGE_LIMIT = 4000
  # topics.json is the owner's to edit, so it is not one of them
  OWN_FILES = %r{\A(\.miko/(?!topics\.json).+\.json|Miko Links\.md)\z}
  ATTRIBUTES = File.join(__dir__, 'notes.gitattributes')

  module_function

  # Telegram only gives bots the audio, so the text is made here.
  def transcribe(audio)
    Tempfile.create('miko', binmode: true) do |file|
      file.write(audio)
      file.flush
      decode = ['ffmpeg', '-loglevel', 'error', '-i', file.path, '-ac', '1', '-ar', '16000', '-f', 'f32le', '-']
      pcm = capture(*decode)
      capture('miko-transcribe', MODELS_DIR, LANGUAGES, stdin_data: pcm).force_encoding('UTF-8').strip
    end
  end

  def download(token, file_path)
    response = Net::HTTP.get_response(URI("https://api.telegram.org/file/bot#{token}/#{file_path}"))
    raise "could not download the audio (HTTP #{response.code})" unless response.is_a?(Net::HTTPSuccess)

    response.body
  end

  def capture(*command, **options)
    out, err, status = Open3.capture3(*command, binmode: true, **options)
    raise "#{command.first} failed: #{err.strip}" unless status.success?

    out
  end

  # The command name is fixed and passed as a pair, so Ruby never hands the text to a shell.
  def anx(text)
    rest = text.sub(/\Aanx/i, '')
    args = begin
      Shellwords.split(rest)
    rescue ArgumentError # a lone quote, as in "don't"
      rest.split
    end
    out, = Open3.capture2e(%w[anx anx], *args)
    out.strip.empty? ? 'anx had nothing to say' : out
  rescue Errno::ENOENT
    'anx is not installed where I live'
  end

  # Returns the file the note went to.
  def save_note(folder, note, now = Time.now)
    path = File.join(folder, "chat-#{now.strftime('%Y-%m-%d')}.md")
    File.write(path, "#{note}\n\n", mode: 'a')
    path
  end

  # False when the old note is no longer there to be replaced.
  def replace_note(path, old, new)
    content = File.read(path)
    at = content.rindex("#{old}\n\n")
    return false unless at

    content[at, old.length] = new
    File.write(path, content)
    true
  rescue Errno::ENOENT
    false
  end

  # Commits, takes in remote changes and pushes. True when the notes reached the remote.
  # Committing first means a failed rebase can always be undone without touching a note.
  def sync(folder, now = Time.now)
    # Off its branch (someone is mid-rebase): a commit here could get lost
    return false unless system('git', 'symbolic-ref', '--quiet', 'HEAD', chdir: folder, out: File::NULL)

    message = "Miko Notes Updated at #{now.strftime('%Y-%m-%d %H:%M:%S')}"
    _, committed = Open3.capture2('git-magic', '-a', '-m', message, stdin_data: "\n", chdir: folder)
    return false unless committed.success?

    # Both sides only add lines to a day's chat, so on overlap git keeps both.
    unless system('git', '-c', "core.attributesFile=#{ATTRIBUTES}", 'pull', '--rebase', '--quiet', chdir: folder)
      unless keep_own_files(folder)
        system('git', 'rebase', '--abort', chdir: folder, err: File::NULL)
        return false
      end
    end
    system('git', 'push', '--quiet', chdir: folder)
  end

  # Runs the block on up-to-date notes. It returns its result and the paths it changed, which become a commit of their own.
  # When that can't be pushed only this commit is taken back, and the next run does it again.
  # Returns the block's result, or nil when nothing was kept.
  def sync_change(folder, message)
    return unless sync(folder)

    result, paths = yield
    return result if paths.empty?

    git = ->(*args) { system({ 'GIT_LITERAL_PATHSPECS' => '1' }, 'git', *args, chdir: folder, out: File::NULL) }
    git.('add', '-A', '--', *paths) && git.('commit', '--quiet', '-m', message, '--', *paths) or
      raise 'the notes were sorted but not committed, the next sync will do that'
    return result if sync(folder)

    # Looked up only now, because taking in remote changes gives the commit a new name
    ours = capture('git', 'log', '--format=%H', '--fixed-strings', "--grep=#{message}", '@{upstream}..HEAD', chdir: folder).split
    ours.each do |commit|
      next if git.('rebase', '--quiet', '--onto', "#{commit}^", commit)

      git.('rebase', '--abort')
      raise "commit #{commit[0, 7]} could not be pushed or taken back"
    end
    nil
  end

  # Finishes a rebase that only stopped at files Miko writes by itself: its version wins.
  def keep_own_files(folder)
    100.times do
      clashes = Open3.capture2('git', 'diff', '--name-only', '--diff-filter=U', '-z', chdir: folder)[0].split("\0")
      return false if clashes.empty? || !clashes.all? { |path| OWN_FILES.match?(path) }

      system('git', 'checkout', '--quiet', '--theirs', '--', *clashes, chdir: folder)
      system('git', 'add', '--', *clashes, chdir: folder)
      return true if system({ 'GIT_EDITOR' => 'true' }, 'git', '-c', "core.attributesFile=#{ATTRIBUTES}", 'rebase', '--continue', chdir: folder, out: File::NULL)
    end
    false
  end

  def redact(text)
    text.to_s.gsub(/\d{6,}:[\w-]{20,}/, '<token>')
  end

  def split(text)
    text.scan(/.{1,#{MESSAGE_LIMIT}}/mo)
  end
end
