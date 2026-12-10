module BTAP
  module LinearRegression
    @extrapolation_boundaries_exceeded = false

    # Read and reset the error to not carry over from previous calls in the case
    # of using this module across different facilities.
    # @return [TrueClass|FalseClass]
    def self.extrapolation_boundaries_exceeded?
      value = @extrapolation_boundaries_exceeded
      @extrapolation_boundaries_exceeded = false
      return value
    end

    # @param message [String]
    # @return [String]
    def self.fmt(message)
      return "#{[BTAP::LinearRegression]} #{message}"
    end

    # Interpolate a 2D array for the dependent variable `x2` and get the
    # y-intercept. Sets the extrapolation class variable if extrapolation
    # boundaries were exceeded.
    # @param x_y_array           [Array[Array]] 2D array of floats.
    # @param x2                  [Float]        Dependent variable to be
    #                                           interpolated.
    # @param extrapolation_range [Float]
    # @return [[Float, String]] The interpolated y-intercept and the warning
    #                           message, "OK" if none.
    def self.interpolate(x_y_array:, x2:, extrapolation_range: 0.02)
      notes = "OK"
      array = x_y_array.uniq.sort { |a, b| a[0] <=> b[0] }
      extrapolation_percent = extrapolation_range * 100

      if array.empty? 
        return 0.0, fmt("Empty array given for interpolation, returning zero.")
      elsif array.size == 1
        return array.first[1].to_f, notes
      end

      x_lower_bound = (1.0 - extrapolation_range) * array[0][0]
      x_upper_bound = (1.0 + extrapolation_range) * array[-1][0]
      y_lower_bound = (1.0 - extrapolation_range) * array[0][1]
      y_upper_bound = (1.0 + extrapolation_range) * array[-1][1]

      if x2 < x_lower_bound
        return y_lower_bound, fmt("Warning: Dependent variable #{x2} precedes the lower bound " \
                            "(#{x_lower_bound}) for the #{extrapolation_percent}% range. Returning the lower " \
                            "bound.")
      elsif x2 > x_upper_bound
        @extrapolation_boundaries_exceeded = true
        return y_upper_bound, fmt("Warning: Dependent variable #{x2} exceeds the upper bound " \
                            "(#{x_upper_bound}) for the #{extrapolation_percent}% range. Returning the upper " \
                            "bound.")
      elsif x2 < array.first[0].to_f

        # Extrapolate down using first and second cost value to this
        # out-of-range input.
        x_array      = [array[0][0].to_f, array[1][0].to_f]
        y_array      = [array[0][1].to_f, array[1][1].to_f]
        linear_model = LinearModel.new(x_array, y_array)
        y2           = linear_model.y_intercept + linear_model.slope * x2
        return y2, notes
      elsif x2 > array.last[0].to_f

        # Extrapolate up using second to last and last cost value to this
        # out-of-range input.
        x_array      = [array[-2][0].to_f, array[-1][0].to_f]
        y_array      = [array[-2][1].to_f, array[-1][1].to_f]
        linear_model = LinearModel.new(x_array, y_array)
        y2           = linear_model.y_intercept + linear_model.slope * x2
        return y2, notes
      else
        array.each_index do |counter|

          # skip last value.
          next if array[counter] == array.last

          x0 = array[counter][0]
          y0 = array[counter][1]
          x1 = array[counter + 1][0]
          y1 = array[counter + 1][1]

          # Skip if x2 is not between x0 and x1.
          next if x2 < x0 || x2 > x1

          y2 = y0 # Just in-case x0, x1 and x2 are identical.
          if (x1 - x0) > 0.0
            y2 = y0.to_f + ((y1 - y0).to_f * (x2 - x0).to_f / (x1 - x0).to_f)
          end
          return y2, notes
        end
      end
    end

    # Weights of each point of `x_y_array` in the value returned by
    # `interpolate` with the same arguments, i.e. the interpolated value is
    # the sum of each point's y multiplied by its weight. Used to break down an
    # interpolated value into the points it is derived from. Duplicate points
    # are only given weight once. Does not set the extrapolation class
    # variable.
    # @param x_y_array           [Array[Array]] 2D array of floats.
    # @param x2                  [Float]        Dependent variable to be
    #                                           interpolated.
    # @param extrapolation_range [Float]
    # @return [Array[Float]] Weight of each point of `x_y_array`.
    def self.interpolation_weights(x_y_array: [], x2: nil, extrapolation_range: 0.02)
      weights = Array.new(x_y_array.size, 0.0)
      array   = x_y_array.uniq.sort { |a, b| a[0] <=> b[0] }
      return weights if array.empty? || x2.nil?

      # Assigns a weight to a point of the sorted array.
      set_weight = lambda { |sorted_index, weight| weights[x_y_array.index(array[sorted_index])] += weight }

      # Assigns the weights of the line through two points of the sorted array.
      set_line_weights = lambda do |i0, i1|
        x0 = array[i0][0].to_f
        x1 = array[i1][0].to_f
        upper_weight = (x1 - x0) > 0.0 ? (x2 - x0).to_f / (x1 - x0) : 0.0
        set_weight.call(i0, 1.0 - upper_weight)
        set_weight.call(i1, upper_weight)
      end

      if array.size == 1
        set_weight.call(0, 1.0)
      elsif x2 < (1.0 - extrapolation_range) * array[0][0]
        set_weight.call(0, 1.0 - extrapolation_range)
      elsif x2 > (1.0 + extrapolation_range) * array[-1][0]
        set_weight.call(-1, 1.0 + extrapolation_range)
      elsif x2 < array.first[0].to_f
        set_line_weights.call(0, 1)
      elsif x2 > array.last[0].to_f
        set_line_weights.call(-2, -1)
      else
        index = (0...(array.size - 1)).find { |i| x2 >= array[i][0] && x2 <= array[i + 1][0] }
        set_line_weights.call(index, index + 1) unless index.nil?
      end
      return weights
    end

    class LinearModel
      def initialize(xs, ys)
        @xs, @ys = xs, ys
        if @xs.length != @ys.length
          raise "Unbalanced data. xs need to be same length as ys"
        end
      end

      def y_intercept
        return mean(@ys) - (slope * mean(@xs))
      end

      def slope
        x_mean = mean(@xs)
        y_mean = mean(@ys)

        numerator = (0...@xs.length).reduce(0) do |sum, i|
          sum + ((@xs[i] - x_mean) * (@ys[i] - y_mean))
        end

        denominator = @xs.reduce(0) do |sum, x|
          sum + ((x - x_mean) ** 2)
        end

        return (numerator / denominator)
      end

      def mean(values)
        total = values.reduce(0) { |sum, x| x + sum }
        return Float(total) / Float(values.length)
      end
    end
  end
end


