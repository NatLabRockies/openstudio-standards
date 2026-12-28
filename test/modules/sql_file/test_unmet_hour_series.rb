require_relative '../../helpers/minitest_helper'
require 'minitest/mock'

class TestUnmetHourSeries < Minitest::Test
  SQL = OpenstudioStandards::SqlFile
  TimePoint = Struct.new(:seconds) do
    def -(other)
      OpenStudio::Time.new(0, 0, 0, seconds - other.seconds)
    end

    def to_s
      seconds.to_s
    end
  end
  Series = Struct.new(:start_time, :date_times, :samples) do
    # rubocop:disable Naming/MethodName
    alias_method :startDateTime, :start_time
    alias_method :dateTimes, :date_times
    # rubocop:enable Naming/MethodName
    alias_method :values, :samples
  end
  OptionalSeries = Struct.new(:value) do
    def empty?
      value.nil?
    end

    def get
      value
    end
  end

  def setup
    @model = OpenStudio::Model::Model.new
    @zone = OpenStudio::Model::ThermalZone.new(@model)
    start = TimePoint.new(0)
    times = [TimePoint.new(900), TimePoint.new(1800)]
    @series = {
      'Zone Air Temperature' => Series.new(start, times, [18.0, 19.0]),
      'Zone Thermostat Heating Setpoint Temperature' => Series.new(start, times, [20.0, 20.0]),
      'Zone People Occupant Count' => Series.new(start, times, [1.0, 0.1]),
      'Zone Heating Setpoint Not Met While Occupied Time' => Series.new(start, times, [0.25, 0.1])
    }
    data = @series
    @sql = Object.new
    @sql.define_singleton_method(:==) do |other|
      raise TypeError, 'SQL equality requires a SQL file' if other == false

      equal?(other)
    end
    # These methods implement the OpenStudio SqlFile API.
    # rubocop:disable Naming/MethodName
    @sql.define_singleton_method(:connectionOpen) { true }
    @sql.define_singleton_method(:timeSeries) { |_period, _frequency, variable, _key| OptionalSeries.new(data[variable]) }
    # rubocop:enable Naming/MethodName
  end

  def read_series
    SQL.stub(:model_get_sql_file, @sql) do
      SQL.thermal_zone_get_unmet_temperature_series(@zone, period: 'Annual')
    end
  end

  def test_aligned_values_and_partial_timestep_unmet_hours
    before = @model.to_s
    result = read_series
    assert_equal(['900', '1800'], result[:times])
    assert_equal([0.25, 0.25], result[:durations])
    assert_equal([0.25, 0.1], result[:unmet])
    assert_equal([1.0, 0.1], result[:occupancy])
    assert_empty(result[:missing])
    assert_equal(before, @model.to_s)
    assert_raises(ArgumentError) { SQL.thermal_zone_get_unmet_temperature_series(@zone, mode: 'Invalid', period: 'Annual') }
  end

  def test_missing_misaligned_and_invalid_results_are_not_assumed_zero
    @series.delete('Zone People Occupant Count')
    assert_includes(read_series[:missing], 'Zone People Occupant Count')
    @series['Zone People Occupant Count'] = Series.new(TimePoint.new(0), [TimePoint.new(900), TimePoint.new(2700)], [1.0, 1.0])
    assert_includes(read_series[:error], 'do not align')
    @series['Zone People Occupant Count'] = Series.new(TimePoint.new(0), [TimePoint.new(900), TimePoint.new(1800)], [1.0, 1.0])
    @series['Zone Heating Setpoint Not Met While Occupied Time'].samples[0] = 0.5
    assert_includes(read_series[:error], 'invalid')
  end

  def test_zone_summary_escapes_apostrophes
    @zone.setName("Director's Office")
    queries = []
    # rubocop:disable Naming/MethodName
    @sql.define_singleton_method(:execAndReturnFirstDouble) do |query|
      queries << query
      OpenStudio::OptionalDouble.new(12.0)
    end
    # rubocop:enable Naming/MethodName
    SQL.stub(:model_get_sql_file, @sql) do
      assert_equal(12.0, SQL.thermal_zone_get_annual_occupied_unmet_heating_hours(@zone))
      assert_equal(12.0, SQL.thermal_zone_get_annual_occupied_unmet_cooling_hours(@zone))
    end
    assert(queries.all? { |query| query.include?("DIRECTOR''S OFFICE") })
  end
end
