require_relative '../helpers/minitest_helper'

# Checks that the logger (channel) name passed to OpenStudio.logFree matches the file the call is in.
# The name is 'openstudio.standards.' followed by the folders of the file below lib/openstudio-standards/
# (dot-separated, without the leading 'standards' folder) and the object in the file name, e.g.
#   standards/ashrae_90_1_prm/ashrae_90_1_prm.Model.rb -> openstudio.standards.ashrae_90_1_prm.Model
#   standards/Standards.Model.rb                       -> openstudio.standards.Model
#   hvac/create_hvac_system.rb                         -> openstudio.standards.hvac.create_hvac_system
#   ../openstudio-standards.rb (lib/openstudio-standards.rb) -> openstudio.standards
class LoggerNamesTest < Minitest::Test
  LIB_DIR = File.expand_path('../../lib/openstudio-standards', __dir__)

  # The library entry point, next to the library folder, as a path relative to lib/openstudio-standards
  ROOT_FILE = '../openstudio-standards.rb'.freeze

  # Folders that are not checked
  EXCLUDED_DIRS = ['btap'].freeze

  # Generated, git-ignored files that are not checked. do_not_edit_metaclasses.rb is written by
  # save_meta_classes_to_file (e.g. by `rake doc`) and logs to the logger of its generator,
  # prototypes/common/prototype_metaprogramming.rb, which is checked instead.
  EXCLUDED_FILES = ['prototypes/common/do_not_edit_metaclasses.rb'].freeze

  # Loggers that are intentionally not named after their file
  EXCLUDED_LOGGERS = ['prm.log'].freeze

  # logFree calls whose logger argument is a literal that is not a logger name (missing argument or message in
  # the logger position). These are existing bugs, fix them and remove them from this list; do not add new ones.
  KNOWN_MALFORMED_CALLS = [
    'qaqc/create_results.rb',
    'prototypes/common/objects/Prototype.Model.rb',
    'standards/necb/NECB2011/autozone.rb'
  ].freeze

  LOGGER_LITERAL = /logFree\(\s*OpenStudio::\w+\s*,\s*(?<quote>['"])(?<logger>[\w:.-]+)\k<quote>(?=\s*,)/
  ANY_LITERAL = /logFree\(\s*OpenStudio::\w+\s*,\s*(?<quote>['"])(?<arg>.*?)\k<quote>/

  # Expected logger name for a file
  #
  # @param relative_path [String] path of the file relative to lib/openstudio-standards
  # @return [String] expected logger name
  def expected_logger_name(relative_path)
    return 'openstudio.standards' if relative_path == ROOT_FILE

    parts = relative_path.delete_suffix('.rb').split('/')
    file_name = parts.pop
    dirs = parts
    dirs = dirs.drop(1) if dirs.first == 'standards'
    file_name = file_name.delete_prefix('Standards.')
    last_dir = dirs.last
    if last_dir
      if file_name == last_dir
        file_name = nil
      elsif file_name.start_with?("#{last_dir}.")
        file_name = file_name.delete_prefix("#{last_dir}.")
      elsif file_name.start_with?("#{last_dir}_") && file_name.delete_prefix("#{last_dir}_").match?(/\A[A-Z]/)
        file_name = file_name.delete_prefix("#{last_dir}_")
      end
    end
    return (['openstudio', 'standards'] + dirs + [file_name].compact).join('.')
  end

  # Ruby files of the library that are checked, as paths relative to lib/openstudio-standards
  def library_files
    files = Dir.glob("#{LIB_DIR}/**/*.rb").map { |path| path.delete_prefix("#{LIB_DIR}/") }.reject do |relative_path|
      EXCLUDED_DIRS.include?(relative_path.split('/').first) || EXCLUDED_FILES.include?(relative_path)
    end
    return files + [ROOT_FILE]
  end

  def test_logger_names_match_file
    failures = []
    library_files.each do |relative_path|
      expected = expected_logger_name(relative_path)
      File.read("#{LIB_DIR}/#{relative_path}", encoding: 'UTF-8').scan(LOGGER_LITERAL) do
        logger = Regexp.last_match[:logger]
        next if EXCLUDED_LOGGERS.include?(logger)

        line = Regexp.last_match.pre_match.count("\n") + 1
        failures << "#{relative_path}:#{line} logs to '#{logger}', expected '#{expected}'" unless logger == expected
      end
    end
    assert_empty(failures, "#{failures.size} logFree call(s) use a logger name that does not match their file. " \
                           "Use 'openstudio.standards.<folders>.<object>' (see this test's header):\n#{failures.first(50).join("\n")}")
  end

  def test_logger_argument_is_a_logger_name
    failures = []
    library_files.each do |relative_path|
      next if KNOWN_MALFORMED_CALLS.include?(relative_path)

      File.read("#{LIB_DIR}/#{relative_path}", encoding: 'UTF-8').scan(ANY_LITERAL) do
        arg = Regexp.last_match[:arg]
        next if arg.match?(/\A[\w:.-]+\z/)

        line = Regexp.last_match.pre_match.count("\n") + 1
        failures << "#{relative_path}:#{line} passes '#{arg[0, 40]}' where a logger name is expected"
      end
    end
    assert_empty(failures, "logFree needs a logger name as second argument, then the message:\n#{failures.join("\n")}")
  end

  def test_root_file_is_checked
    assert_includes(library_files, ROOT_FILE)
    assert(File.exist?("#{LIB_DIR}/#{ROOT_FILE}"), "#{ROOT_FILE} does not exist, update ROOT_FILE.")
  end

  def test_expected_logger_name
    assert_equal('openstudio.standards.ashrae_90_1_prm.Model', expected_logger_name('standards/ashrae_90_1_prm/ashrae_90_1_prm.Model.rb'))
    assert_equal('openstudio.standards.ashrae_90_1_prm', expected_logger_name('standards/ashrae_90_1_prm/ashrae_90_1_prm.rb'))
    assert_equal('openstudio.standards.ashrae_90_1_prm.WaterHeaterMixed', expected_logger_name('standards/ashrae_90_1_prm/ashrae_90_1_prm_WaterHeaterMixed.rb'))
    assert_equal('openstudio.standards.Model', expected_logger_name('standards/Standards.Model.rb'))
    assert_equal('openstudio.standards.hvac.create_hvac_system', expected_logger_name('hvac/create_hvac_system.rb'))
    assert_equal('openstudio.standards', expected_logger_name(ROOT_FILE))
  end
end
