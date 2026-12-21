{ config, pkgs, ... }:
let
  # Feel of Sebastian's light switch, shared by the dim and colour keys.
  # Holding a key sweeps the whole range in `sweepSeconds`, in steps every
  # `repeatSeconds`; a short press moves as far as `pressSeconds` of holding.
  sweepSeconds = 5;
  pressSeconds = 0.2;
  # WiZ lamps ignore transitions and only do a short built-in fade, so holds
  # step often to keep the plateaus between steps short.
  repeatSeconds = 0.2;
  holdFraction = toString (repeatSeconds / sweepSeconds); # of the range per hold step
  pressFraction = toString (pressSeconds / sweepSeconds); # of the range per short press
  repeatMs = builtins.floor (repeatSeconds * 1000);
  # Safety cap for holds: 8 s worth of steps.
  holdMaxSteps = toString (builtins.ceil (8 / repeatSeconds));
  # Dim holds: the brightness follows the clock rather than the lamps'
  # reported state (which lags), and on release it is set to where the sweep
  # had got to. Own setting so it can be tuned apart from colour holds.
  dimRepeatSeconds = 0.2;
  # The lamps show the sweep a little late, so on release the brightness is
  # set to where the sweep was this long before the release reached HA (what
  # was visible when the key was let go), instead of overshooting.
  dimReleaseLagSeconds = 0.3;
  dimRepeatMs = builtins.floor (dimRepeatSeconds * 1000);
  dimHoldMaxSteps = toString (builtins.ceil (8 / dimRepeatSeconds));

in {

  services.home-assistant.config = {
    "automation ui" = "!include automations.yaml";
    "scene ui" = "!include scenes.yaml";

    # Both lamps in Samu's room, controlled as one.
    light = [
      {
        platform = "group";
        name = "Samu's lights";
        unique_id = "samu_s_lights";
        entities = [ "light.samu" "light.samu_star" ];
      }
    ];

    # Dew points for the Zigbee temperature/humidity sensors, which (unlike
    # the RuuviTags via radd) report none of their own. Same Magnus formula
    # over water as radd (src/dewpoint.rs): a = 17.62, b = 243.12 °C. No frost
    # points: these are all heated rooms, so the dew point stays above 0 °C.
    template = [
      {
        sensor = map (room: {
          name = "${room.name} dewpoint";
          unique_id = "${room.id}_dewpoint";
          device_class = "temperature";
          state_class = "measurement";
          unit_of_measurement = "°C";
          availability = "{{ has_value('${room.temperature}') and states('${room.humidity}') | float(0) > 0 }}";
          state = ''
            {% set t = states('${room.temperature}') | float %}
            {% set rh = states('${room.humidity}') | float %}
            {% set g = 17.62 * t / (243.12 + t) + log(rh / 100) %}
            {{ (243.12 * g / (17.62 - g)) | round(1) }}
          '';
        }) [
          {
            name = "Living room";
            id = "living_room";
            temperature = "sensor.ewelink_snzb_02p_temperature";
            humidity = "sensor.ewelink_snzb_02p_humidity";
          }
          {
            name = "Samu's room";
            id = "samu_s_room";
            temperature = "sensor.sensor_samu_s_room_temperature";
            humidity = "sensor.sensor_samu_s_room_humidity";
          }
          {
            name = "Ilona's room";
            id = "ilona_s_room";
            temperature = "sensor.ewelink_snzb_02p_temperature_2";
            humidity = "sensor.ewelink_snzb_02p_humidity_2";
          }
          {
            name = "Bathroom";
            id = "upper_bathroom";
            temperature = "sensor.sensor_bathroom_temperature";
            humidity = "sensor.sensor_bathroom_humidity";
          }
        ];
      }
    ];

    # Last colour preset (mired) sent by Sebastian's switch. Its two colour
    # arrows step through the same preset cycle in opposite directions, so the
    # direction of a press is only visible relative to the previous preset.
    input_number.sebastian_switch_colour_preset = {
      name = "Sebastian's switch last colour preset";
      min = 0;
      max = 1000;
      step = 1;
      mode = "box";
    };

    # Start of the running dim hold on Sebastian's switch, as
    # "start brightness p|start timestamp|direction", so the release can work
    # out where the sweep had got to. Empty when no hold is running.
    input_text.sebastian_room_dim_hold = {
      name = "Sebastian's room dim hold start";
      max = 100;
    };

    script = {
      # Sends a light command and makes sure every lamp took it. Zigbee drops a
      # command now and then (MAC_NO_ACK, "device did not respond"); then the
      # call fails for that lamp only. This ignores such errors, checks each
      # lamp's state afterwards (on/off, brightness, colour temperature) and
      # sends the command again to the lamps that missed it, up to `attempts`
      # times in all. Groups are checked per member lamp.
      # Use this for every light command in scripts and automations.
      light_set = {
        alias = "Set lights reliably";
        icon = "mdi:lightbulb-auto";
        mode = "parallel";
        max = 50;
        fields = {
          lights.description = "Light or light group";
          settings.description = "light.turn_on data (brightness, brightness_pct, color_temp_kelvin, rgb_color, transition); only transition is used when turning off";
          turn_off.description = "true to turn the lights off instead";
          attempts.description = "Tries in all (default 3); 1 just ignores a failed command";
        };
        sequence = [
          {
            variables = {
              lamps = "{{ expand(lights) | map(attribute='entity_id') | list }}";
              want = "{{ settings | default({}) }}";
              off_wanted = "{{ turn_off | default(false) | bool }}";
              tries = "{{ attempts | default(3) | int }}";
              todo = "{{ lights }}";
            };
          }
          {
            repeat = {
              sequence = [
                {
                  "if" = [ { condition = "template"; value_template = "{{ repeat.index > 1 }}"; } ];
                  "then" = [ { delay.seconds = 1; } ];
                }
                {
                  "if" = [ { condition = "template"; value_template = "{{ off_wanted }}"; } ];
                  "then" = [
                    {
                      action = "light.turn_off";
                      target.entity_id = "{{ todo }}";
                      data = "{{ {'transition': want.transition} if want.transition is defined else {} }}";
                      continue_on_error = true;
                    }
                  ];
                  "else" = [
                    {
                      action = "light.turn_on";
                      target.entity_id = "{{ todo }}";
                      data = "{{ want }}";
                      continue_on_error = true;
                    }
                  ];
                }
                {
                  # Lamps whose state doesn't match the command.
                  variables.todo = ''
                    {% set ns = namespace(bad=[]) %}
                    {% for e in lamps %}
                      {% if off_wanted %}
                        {% set ok = is_state(e, 'off') %}
                      {% else %}
                        {% set ok = is_state(e, 'on') %}
                        {% if want.brightness is defined %}
                          {% set b = want.brightness | int %}
                        {% elif want.brightness_pct is defined %}
                          {% set b = (want.brightness_pct | float * 2.55) | round(0) | int %}
                        {% else %}
                          {% set b = none %}
                        {% endif %}
                        {% if ok and b is not none %}
                          {% set ok = ((state_attr(e, 'brightness') | int(-100)) - b) | abs <= 3 %}
                        {% endif %}
                        {% if ok and want.color_temp_kelvin is defined %}
                          {% set k = [state_attr(e, 'min_color_temp_kelvin') | int(0), [state_attr(e, 'max_color_temp_kelvin') | int(100000), want.color_temp_kelvin | int] | min] | max %}
                          {% set ok = state_attr(e, 'color_mode') == 'color_temp'
                                      and ((state_attr(e, 'color_temp_kelvin') | int(0)) - k) | abs <= k * 0.03 %}
                        {% endif %}
                      {% endif %}
                      {% if not ok %}{% set ns.bad = ns.bad + [e] %}{% endif %}
                    {% endfor %}
                    {{ ns.bad }}
                  '';
                }
              ];
              until = [
                {
                  condition = "template";
                  value_template = "{{ todo | length == 0 or repeat.index >= tries }}";
                }
              ];
            };
          }
        ];
      };

      # Sunrise for Samu's lights. Colour, first `colour_seconds` (10 min): a
      # path across the colour wheel (white in the middle, full saturation at
      # the edge). It starts fully saturated at a deep pinkish red, swings
      # towards pink while slowly losing saturation (pink at 40% halfway),
      # then runs straight to the sun's colour at that time. After that it
      # follows the real sun as colour temperature: whitening quickly at
      # first, levelling off towards 5000 K at full brightness. Each step is
      # sent at the start of its interval and fades for the whole interval, so
      # the first step fades up from off and the last fade ends exactly
      # `duration` seconds after start. Brightness follows a power curve from
      # the lamps' lowest visible level (dim for longer, as the eye perceives
      # it). Stops when someone switches a lamp off or changes its brightness.
      samu_sunrise = {
        alias = "Samu's sunrise";
        icon = "mdi:weather-sunset-up";
        mode = "single";
        variables = {
          target = "light.samu_s_lights";
          duration = 1800;
          steps = 30;
          # Colour of the real sun as it rises: about 2000 K on the horizon,
          # whitening quickly at first and then levelling off towards
          # end_kelvin (exponential approach, time constant kelvin_tau of the
          # duration; 0.28: ~4150 K after 10 min, ~4570 K after 15 min).
          start_kelvin = 2000;
          end_kelvin = 5000;
          kelvin_tau = 0.28;
          # Colour wheel part, as [hue in degrees, saturation in %].
          colour_seconds = 600;
          dawn_hs = [ 357 100 ];
          pink_hs = [ 330 40 ];
          end_brightness = 255;
          # Lowest brightness the Innr lamps visibly show (tested 2026-12-09).
          min_brightness = 2;
          gamma = 2.2;
        };
        sequence = [
          {
            # Separate step: Nix sorts attribute names, and these need the
            # variables above to exist already.
            variables = {
              step_seconds = "{{ duration / steps }}";
              start_ts = "{{ as_timestamp(now()) }}";
              lamps = "{{ expand(target) | map(attribute='entity_id') | list }}";
              # [lamp, state, brightness] of each lamp after the last step.
              snapshot = [ ];
            };
          }
          {
            repeat = {
              count = "{{ steps }}";
              sequence = [
                {
                  variables = {
                    i = "{{ repeat.index }}";
                    step_brightness = "{{ (min_brightness + (end_brightness - min_brightness) * (repeat.index / steps) ** gamma) | round(0) | int }}";
                    # Seconds from the start at which this step's fade ends.
                    t = "{{ repeat.index * duration / steps }}";
                  };
                }
                {
                  variables.step_kelvin = ''
                    {% set f = (1 - e ** (-(t / duration) / kelvin_tau)) / (1 - e ** (-1 / kelvin_tau)) %}
                    {{ (start_kelvin + (end_kelvin - start_kelvin) * f) | round(0) | int }}
                  '';
                }
                {
                  variables.step_settings = ''
                    {% if t <= colour_seconds %}
                      {% set half = colour_seconds / 2 %}
                      {% if t <= half %}
                        {# Towards pink along the hue, saturation dropping slowly at first. #}
                        {% set u = t / half %}
                        {% set h = dawn_hs[0] + (pink_hs[0] - dawn_hs[0]) * u %}
                        {% set s = dawn_hs[1] - (dawn_hs[1] - pink_hs[1]) * u ** 2 %}
                      {% else %}
                        {# The sun colour of step_kelvin on the colour wheel, with the
                           formula HA itself uses (valid up to 6600 K, red is the
                           largest channel). #}
                        {% set k = step_kelvin / 100 %}
                        {% set g = [0, [255, 99.4708025861 * log(k) - 161.1195681661] | min] | max %}
                        {% set b = 0 if k <= 19 else [0, [255, 138.5177312231 * log(k - 10) - 305.0447927307] | min] | max %}
                        {% set eh = (60 * (g - b) / (255 - b)) % 360 %}
                        {% set es = (255 - b) / 255 * 100 %}
                        {# Straight line from pink to there, across the wheel. #}
                        {% set v = (t - half) / half %}
                        {% set px = pink_hs[1] * cos(pink_hs[0] * pi / 180) %}
                        {% set py = pink_hs[1] * sin(pink_hs[0] * pi / 180) %}
                        {% set x = px + (es * cos(eh * pi / 180) - px) * v %}
                        {% set y = py + (es * sin(eh * pi / 180) - py) * v %}
                        {% set h = (atan2(y, x) * 180 / pi) % 360 %}
                        {% set s = sqrt(x * x + y * y) %}
                      {% endif %}
                      {{ {'brightness': step_brightness,
                          'hs_color': [h | round(1), s | round(1)],
                          'transition': step_seconds} }}
                    {% else %}
                      {{ {'brightness': step_brightness, 'color_temp_kelvin': step_kelvin, 'transition': step_seconds} }}
                    {% endif %}
                  '';
                }
                {
                  "if" = [
                    {
                      condition = "template";
                      # Someone changed a lamp since the last step. Compared per
                      # lamp with its state right after that step, so a lamp
                      # that missed a step (still in its old state) doesn't
                      # count as changed.
                      value_template = ''
                        {% set ns = namespace(changed=false) %}
                        {% for e, s, b in snapshot %}
                          {% set nb = state_attr(e, 'brightness') %}
                          {% if states(e) != s or (b is none) != (nb is none)
                                or (b is not none and nb is not none and (nb - b) | abs > 5) %}
                            {% set ns.changed = true %}
                          {% endif %}
                        {% endfor %}
                        {{ i > 1 and ns.changed }}
                      '';
                    }
                  ];
                  "then" = [
                    { stop = "Lights were changed by hand during the sunrise."; }
                  ];
                }
                {
                  action = "script.light_set";
                  data = {
                    lights = "{{ target }}";
                    settings = "{{ step_settings }}";
                  };
                }
                {
                  variables.snapshot = ''
                    {% set ns = namespace(s=[]) %}
                    {% for e in lamps %}
                      {% set ns.s = ns.s + [[e, states(e), state_attr(e, 'brightness')]] %}
                    {% endfor %}
                    {{ ns.s }}
                  '';
                }
                {
                  # Wait until this step's fade ends, measured from the start so
                  # small delays don't add up. Not after the last step.
                  "if" = [
                    {
                      condition = "template";
                      value_template = "{{ i < steps }}";
                    }
                  ];
                  "then" = [
                    {
                      delay.seconds = "{{ [start_ts + i * step_seconds - as_timestamp(now()), 0] | max | round(3) }}";
                    }
                  ];
                }
              ];
            };
          }
        ];
      };

      # Starts the WiZ bulb's built-in "Wake-up" effect (scene.wake_up) in the
      # bedroom, making sure it goes through: if the lamp is unreachable
      # (WiFi), waits up to 15 minutes for it; then sends the scene until the
      # lamp reports on, every 15 s for up to 5 minutes. Never resends once
      # the lamp is on, so a running wake-up isn't restarted.
      bedroom_wake_up = {
        alias = "Bedroom wake-up";
        icon = "mdi:weather-sunset-up";
        mode = "single";
        sequence = [
          {
            "if" = [
              {
                condition = "state";
                entity_id = "light.bedroom";
                state = [ "unavailable" "unknown" ];
              }
            ];
            "then" = [
              {
                wait_template = "{{ states('light.bedroom') not in ['unavailable', 'unknown'] }}";
                timeout.minutes = 15;
                continue_on_timeout = false;
              }
            ];
          }
          {
            condition = "template";
            value_template = "{{ not is_state('light.bedroom', 'on') }}";
          }
          {
            repeat = {
              sequence = [
                {
                  action = "scene.turn_on";
                  target.entity_id = "scene.wake_up";
                  continue_on_error = true;
                }
                {
                  wait_template = "{{ is_state('light.bedroom', 'on') }}";
                  timeout.seconds = 15;
                  continue_on_timeout = true;
                }
              ];
              until = [
                {
                  condition = "template";
                  value_template = "{{ is_state('light.bedroom', 'on') or repeat.index >= 20 }}";
                }
              ];
            };
          }
        ];
      };

      # Evening fade-out of Samu's night light, 20:00 to 20:59: brightness
      # follows the same 2.2 gamma curve as the sunrise, in reverse, from the
      # lamps' brightness at 20:00 (or start_brightness if they are off or at
      # manual_above or brighter then) down to the lamps' lowest visible level (2; 1 looks
      # off on these lamps), then the lights go off. One step per minute that
      # fades for the whole minute. A step only ever lowers the brightness: it
      # is skipped if the lights are off, already at or below the step's
      # level, or at manual_above or brighter (switched to bright on purpose).
      # So turning the night light back on later in the hour joins the fade
      # where it is.
      samu_nightlight_fade = {
        alias = "Samu's nightlight fade";
        icon = "mdi:weather-night";
        mode = "single";
        variables = {
          target = "light.samu_s_lights";
          duration = 3540;
          steps = 59;
          start_brightness = 152;
          # Lowest brightness the Innr lamps visibly show (tested 2026-12-09).
          min_brightness = 2;
          gamma = 2.2;
          manual_above = 200;
        };
        sequence = [
          {
            variables = {
              step_seconds = "{{ duration / steps }}";
              start_ts = "{{ as_timestamp(now()) }}";
              # Fade from the lamps' brightness at the start, so a dim night
              # light still fades for the whole hour; start_brightness if
              # they are off or bright then.
              start_level = ''
                {% set b = state_attr(target, 'brightness') %}
                {{ b | int if is_state(target, 'on') and b is not none and min_brightness < b | int < manual_above
                   else start_brightness }}
              '';
            };
          }
          {
            repeat = {
              count = "{{ steps }}";
              sequence = [
                {
                  variables = {
                    i = "{{ repeat.index }}";
                    step_brightness = "{{ (min_brightness + (start_level - min_brightness) * (1 - repeat.index / steps) ** gamma) | round(0) | int }}";
                  };
                }
                {
                  "if" = [
                    {
                      condition = "template";
                      value_template = ''
                        {% set b = state_attr(target, 'brightness') %}
                        {{ is_state(target, 'on') and b is not none
                           and step_brightness < b | int < manual_above }}
                      '';
                    }
                  ];
                  "then" = [
                    {
                      action = "script.light_set";
                      data = {
                        lights = "{{ target }}";
                        settings = {
                          brightness = "{{ step_brightness }}";
                          transition = "{{ step_seconds }}";
                        };
                      };
                    }
                  ];
                }
                {
                  # Wait until this step's fade ends (also after the last one,
                  # so the lights reach the minimum before going off).
                  delay.seconds = "{{ [start_ts + i * step_seconds - as_timestamp(now()), 0] | max | round(3) }}";
                }
              ];
            };
          }
          {
            "if" = [
              {
                condition = "template";
                value_template = ''
                  {% set b = state_attr(target, 'brightness') %}
                  {{ is_state(target, 'on') and b is not none and b | int < manual_above }}
                '';
              }
            ];
            "then" = [
              {
                action = "script.light_set";
                data = {
                  lights = "{{ target }}";
                  turn_off = true;
                  settings.transition = 5;
                };
              }
            ];
          }
        ];
      };

      ########################
      ### Sebastian's room ###
      ########################

      # One brightness step for Sebastian's room. `direction` is 1 (brighter)
      # or -1 (dimmer). Steps are even in perceived brightness: the step moves
      # p = (b/255)^(1/2.2) by `fraction` of its 0..1 range, not raw brightness.
      # Defaults are a short press (see the `let` at the top of the file).
      sebastian_room_dim_step = {
        alias = "Sebastian's room dim step";
        mode = "queued";
        max = 10;
        fields.direction.description = "1 to brighten, -1 to dim";
        fields.fraction.description = "Change in perceived brightness, 0 to 1 (default: one short press)";
        fields.transition.description = "Fade time in seconds (default 0.3)";
        fields.attempts.description = "Tries if the lamps miss it (default 3)";
        variables.new_brightness = ''
          {% set b = state_attr('light.sebastian_room', 'brightness') | int(1) %}
          {% set p = (b / 255) ** (1 / 2.2) + (fraction | default(${pressFraction}) | float) * (direction | int) %}
          {% set p = [0, [1, p] | min] | max %}
          {{ [1, [255, (255 * p ** 2.2) | round(0) | int] | min] | max }}
        '';
        sequence = [
          {
            condition = "state";
            entity_id = "light.sebastian_room";
            state = "on";
          }
          {
            action = "script.light_set";
            data = {
              lights = "light.sebastian_room";
              settings = {
                brightness = "{{ new_brightness }}";
                transition = "{{ transition | default(0.3) }}";
              };
              attempts = "{{ attempts | default(3) }}";
            };
          }
        ];
      };

      # One colour-temperature step for Sebastian's room, in mired
      # (1,000,000 / kelvin): perceived colour difference is roughly even in
      # mired, so equal mired steps look equal at warm and cool ends alike.
      # `direction` is 1 (cooler, fewer mired) or -1 (warmer); the step is
      # `fraction` of the lamps' range in mired. The result is clamped to the
      # lamps' range and sent as color_temp_kelvin (mired is deprecated in HA).
      # If the lamps are in colour mode (no colour temperature), it starts
      # from 3500 K. Defaults are a short press (see the `let` at the top).
      sebastian_room_colour_step = {
        alias = "Sebastian's room colour step";
        mode = "queued";
        max = 10;
        fields.direction.description = "1 for cooler, -1 for warmer";
        fields.fraction.description = "Share of the colour range in mired, 0 to 1 (default: one short press)";
        fields.transition.description = "Fade time in seconds (default 0.3)";
        fields.attempts.description = "Tries if the lamps miss it (default 3)";
        variables.new_kelvin = ''
          {% set lo = state_attr('light.sebastian_room', 'min_color_temp_kelvin') | int(2200) %}
          {% set hi = state_attr('light.sebastian_room', 'max_color_temp_kelvin') | int(6500) %}
          {% set k = state_attr('light.sebastian_room', 'color_temp_kelvin') %}
          {% set k = 3500 if k is none else k | int %}
          {% set step = (1000000 / lo - 1000000 / hi) * (fraction | default(${pressFraction}) | float) %}
          {% set m = 1000000 / k - step * (direction | int) %}
          {% set m = [1000000 / hi, [1000000 / lo, m] | min] | max %}
          {{ [lo, [hi, (1000000 / m) | round(0) | int] | min] | max }}
        '';
        sequence = [
          {
            condition = "state";
            entity_id = "light.sebastian_room";
            state = "on";
          }
          {
            action = "script.light_set";
            data = {
              lights = "light.sebastian_room";
              settings = {
                color_temp_kelvin = "{{ new_kelvin }}";
                transition = "{{ transition | default(0.3) }}";
              };
              attempts = "{{ attempts | default(3) }}";
            };
          }
        ];
      };

      # While a dim key is held: sweep from dimmest to brightest in
      # `sweepSeconds`, on the same 2.2 gamma curve as short presses. The
      # perceived brightness p moves at a steady rate from where it was when
      # the hold started, computed from the clock, and is sent every
      # `dimRepeatSeconds`. Stops at either end, when the lights go off, or
      # after ~8 s; the release automation stops it on the switch's `stop`
      # event and sets the brightness the sweep had reached at that moment.
      sebastian_room_dim_hold = {
        alias = "Sebastian's room dim hold";
        mode = "restart";
        fields.direction.description = "1 to brighten, -1 to dim";
        sequence = [
          {
            variables = {
              p0 = "{{ ((state_attr('light.sebastian_room', 'brightness') | int(1)) / 255) ** (1 / 2.2) }}";
              start = "{{ as_timestamp(now()) }}";
            };
          }
          { variables.p = "{{ p0 }}"; }
          {
            action = "input_text.set_value";
            target.entity_id = "input_text.sebastian_room_dim_hold";
            data.value = "{{ p0 }}|{{ start }}|{{ direction | int }}";
          }
          {
            repeat = {
              sequence = [
                { delay.milliseconds = dimRepeatMs; }
                {
                  variables.p = ''
                    {% set p = p0 + (direction | int) * (as_timestamp(now()) - start) / ${toString sweepSeconds} %}
                    {{ [0, [1, p] | min] | max }}
                  '';
                }
                {
                  # No retries mid-sweep: the next step sets an absolute
                  # brightness anyway, and the release sets the final one.
                  action = "script.light_set";
                  data = {
                    lights = "light.sebastian_room";
                    settings = {
                      brightness = "{{ [1, (255 * p ** 2.2) | round(0) | int] | max }}";
                      transition = dimRepeatSeconds;
                    };
                    attempts = 1;
                  };
                }
              ];
              until = [
                {
                  condition = "template";
                  value_template = ''
                    {{ repeat.index >= ${dimHoldMaxSteps}
                       or is_state('light.sebastian_room', 'off')
                       or p <= 0 or p >= 1 }}
                  '';
                }
              ];
            };
          }
        ];
      };

      # While the colour key is held: sweep linearly in mired across the
      # lamps' whole range in `sweepSeconds`, one step every `repeatSeconds`
      # that fades for as long so it glides. Stops on the switch's
      # `stop_move_step` event (see automations), at either end of the range,
      # or after ~8 s.
      sebastian_room_colour_hold = {
        alias = "Sebastian's room colour hold";
        mode = "restart";
        fields.direction.description = "1 for cooler, -1 for warmer";
        sequence = [
          {
            repeat = {
              sequence = [
                {
                  action = "script.sebastian_room_colour_step";
                  data = {
                    direction = "{{ direction }}";
                    fraction = holdFraction;
                    transition = repeatSeconds;
                    # No retries mid-sweep: the next step follows 0.2 s later.
                    attempts = 1;
                  };
                }
                { delay.milliseconds = repeatMs; }
              ];
              until = [
                {
                  condition = "template";
                  value_template = ''
                    {% set k = state_attr('light.sebastian_room', 'color_temp_kelvin') | int(0) %}
                    {% set lo = state_attr('light.sebastian_room', 'min_color_temp_kelvin') | int(2200) %}
                    {% set hi = state_attr('light.sebastian_room', 'max_color_temp_kelvin') | int(6500) %}
                    {{ repeat.index >= ${holdMaxSteps}
                       or ((direction | int) > 0 and k >= hi)
                       or ((direction | int) < 0 and k > 0 and k <= lo) }}
                  '';
                }
              ];
            };
          }
        ];
      };
    };

    "automation manual" = [
      ################
      ### Freezers ###
      ################
      {
        # Pushes an alarm to Sebastian's phone when a freezer has been warmer
        # than -10 °C for 15 minutes (short rises from opening the door don't
        # count), or when its RuuviTag has stopped reporting for 30 minutes.
        alias = "Freezer alarm";
        mode = "parallel";
        triggers = [
          {
            trigger = "numeric_state";
            entity_id = [
              "sensor.ruuvitag_cb346c_ruuvitag_rawv2_tempc" # Freezer
              "sensor.ruuvitag_37a169_ruuvitag_rawv2_tempc" # Basement freezer
            ];
            above = -10;
            for = { hours = 0; minutes = 15; seconds = 0; };
            id = "warm";
          }
          {
            trigger = "state";
            entity_id = [
              "sensor.ruuvitag_cb346c_ruuvitag_rawv2_tempc"
              "sensor.ruuvitag_37a169_ruuvitag_rawv2_tempc"
            ];
            to = [ "unavailable" "unknown" ];
            for = { hours = 0; minutes = 30; seconds = 0; };
            id = "silent";
          }
        ];
        actions = [
          {
            action = "notify.sebastian_s_phone";
            data = {
              title = "{{ area_name(trigger.entity_id) }} alarm";
              message = ''
                {% if trigger.id == 'warm' %}
                  {{ area_name(trigger.entity_id) }} is at {{ states(trigger.entity_id) }} °C (above -10 °C for 15 min).
                {% else %}
                  {{ area_name(trigger.entity_id) }} sensor has not reported for 30 min.
                {% endif %}
              '';
              # Android: deliver immediately and use the alarm channel, so it
              # makes a sound even when normal notifications are quiet.
              data = {
                priority = "high";
                ttl = 0;
                channel = "alarm_stream";
              };
            };
          }
        ];
      }

      ###############
      ### Bedroom ###
      ###############
      {
        # Starts the bedroom wake-up at 06:30, or right after a Home Assistant
        # start until 06:45 if it was down at 06:30. Skipped if the lamp is
        # already on or the wake-up already ran today; the script waits for an
        # unreachable lamp and retries until the lamp is on.
        alias = "Bedroom morning on";
        mode = "single";
        triggers = [
          {
            trigger = "time";
            at = "06:30:00";
            id = "time";
          }
          {
            trigger = "homeassistant";
            event = "start";
            id = "start";
          }
        ];
        conditions = [
          {
            condition = "template";
            value_template = ''
              {% set last = state_attr('script.bedroom_wake_up', 'last_triggered') %}
              {{ (trigger.id == 'time'
                  or today_at('06:30') <= now() < today_at('06:45'))
                 and not is_state('light.bedroom', 'on')
                 and (last is none or as_local(last).date() != now().date()) }}
            '';
          }
        ];
        actions = [
          {
            action = "script.turn_on";
            target.entity_id = "script.bedroom_wake_up";
          }
        ];
      }

      {
        alias = "Bedroom morning off";
        mode = "single";
        triggers = [
          {
            trigger = "time";
            at = "08:50:00";
          }
        ];
        actions = [
          {
            action = "light.turn_off";
            target.entity_id = "light.bedroom";
          }
        ];
      }

      {
        alias = "Bedroom reminder dim";
        mode = "single";
        triggers = [
          {
            trigger = "time";
            at = "19:10:00";
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = "light.bedroom";
            state = "on";
            for = { hours = 0; minutes = 1; seconds = 0; };
          }
          {
            condition = "numeric_state";
            entity_id = "light.bedroom";
            attribute = "brightness";
            above = 150;
          }
        ];
        actions = [
          {
            action = "light.turn_on";
            target.entity_id = "light.bedroom";
            data = {
              transition = 2;
              brightness = 150;
            };
          }
        ];
      }

      ###################
      ### Samu's Room ###
      ###################
      {
        alias = "Samu's room sunrise";
        description = "Starts the 30-minute sunrise so it ends at full brightness at 07:10.";
        mode = "single";
        triggers = [
          {
            trigger = "time";
            at = "06:40:00";
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = "light.samu_s_lights";
            state = "off";
            for = { hours = 0; minutes = 1; seconds = 0; };
          }
        ];
        actions = [
          {
            action = "script.turn_on";
            target.entity_id = "script.samu_sunrise";
          }
        ];
      }

      {
        alias = "Samu's room nightlight fade";
        description = "Fades Samu's night light out on a gamma curve from 20:00 and switches it off at 20:59.";
        mode = "single";
        triggers = [
          {
            trigger = "time";
            at = "20:00:00";
          }
        ];
        actions = [
          {
            action = "script.turn_on";
            target.entity_id = "script.samu_nightlight_fade";
          }
        ];
      }

      {
        alias = "Samu's room morning off";
        mode = "single";
        triggers = [
          {
            trigger = "time";
            at = "08:50:00";
          }
        ];
        actions = [
          {
            action = "script.light_set";
            data = { lights = "light.samu_s_lights"; turn_off = true; };
          }
        ];
      }

      {
        alias = "Samu's room evening on";
        mode = "single";
        triggers = [
          {
            trigger = "time";
            at = "17:30:00";
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = "light.samu_s_lights";
            state = "off";
            for = { hours = 0; minutes = 1; seconds = 0; };
          }
        ];
        actions = [
          {
            action = "script.light_set";
            data = {
              lights = "light.samu_s_lights";
              settings = {
                brightness = 255;
                transition = 2;
                color_temp_kelvin = 2700;
              };
            };
          }
        ];
      }

      ########################
      ### Sebastian's room ###
      ########################
      # Sebastian's Light Switch (Innr RC 250, ZHA, IEEE 84:ba:20:ff:fe:34:c0:be)
      # has no ZHA device triggers, so these react to its zha_events directly.
      # It sends no separate double-tap events, so only single presses and
      # holds are used.

      # On key: turn on with the lamps' previous brightness and colour.
      {
        alias = "Sebastian's room switch on";
        mode = "single";
        triggers = [
          {
            trigger = "event";
            event_type = "zha_event";
            event_data = { device_ieee = "84:ba:20:ff:fe:34:c0:be"; command = "on"; };
          }
        ];
        actions = [
          {
            action = "script.light_set";
            data.lights = "light.sebastian_room";
          }
        ];
      }

      # Off key.
      {
        alias = "Sebastian's room switch off";
        mode = "single";
        triggers = [
          {
            trigger = "event";
            event_type = "zha_event";
            event_data = { device_ieee = "84:ba:20:ff:fe:34:c0:be"; command = "off"; };
          }
        ];
        actions = [
          {
            action = "script.light_set";
            data = { lights = "light.sebastian_room"; turn_off = true; };
          }
        ];
      }

      # Dim keys, short press (`step`, step_mode 0 = up, 1 = down). While on:
      # one even-looking brightness step. Dim up while off: turn on at the
      # lowest brightness, keeping the previous colour. Dim down while off:
      # nothing.
      {
        alias = "Sebastian's room switch dim step";
        mode = "queued";
        max = 5;
        triggers = [
          {
            trigger = "event";
            event_type = "zha_event";
            event_data = { device_ieee = "84:ba:20:ff:fe:34:c0:be"; command = "step"; };
          }
        ];
        actions = [
          {
            choose = [
              {
                conditions = [
                  { condition = "state"; entity_id = "light.sebastian_room"; state = "on"; }
                ];
                sequence = [
                  {
                    action = "script.sebastian_room_dim_step";
                    data.direction = "{{ 1 if trigger.event.data.params.step_mode == 0 else -1 }}";
                  }
                ];
              }
              {
                conditions = [
                  { condition = "template"; value_template = "{{ trigger.event.data.params.step_mode == 0 }}"; }
                ];
                sequence = [
                  {
                    action = "script.light_set";
                    data = {
                      lights = "light.sebastian_room";
                      settings.brightness = 1;
                    };
                  }
                ];
              }
            ];
          }
        ];
      }

      # Dim keys, hold (`move`, move_mode 0 = up, 1 = down, until `stop`).
      # While on: keep stepping until released. Dim up while off: just turn on
      # at the lowest brightness, without ramping.
      {
        alias = "Sebastian's room switch dim hold";
        mode = "restart";
        triggers = [
          {
            trigger = "event";
            event_type = "zha_event";
            event_data = { device_ieee = "84:ba:20:ff:fe:34:c0:be"; command = "move"; };
          }
        ];
        actions = [
          {
            choose = [
              {
                conditions = [
                  { condition = "state"; entity_id = "light.sebastian_room"; state = "on"; }
                ];
                sequence = [
                  {
                    action = "script.turn_on";
                    target.entity_id = "script.sebastian_room_dim_hold";
                    data.variables.direction = "{{ 1 if trigger.event.data.params.move_mode == 0 else -1 }}";
                  }
                ];
              }
              {
                conditions = [
                  { condition = "template"; value_template = "{{ trigger.event.data.params.move_mode == 0 }}"; }
                ];
                sequence = [
                  {
                    action = "script.light_set";
                    data = {
                      lights = "light.sebastian_room";
                      settings.brightness = 1;
                    };
                  }
                ];
              }
            ];
          }
        ];
      }

      # Dim key released: stop the sweep and set the brightness it had reached.
      {
        alias = "Sebastian's room switch dim release";
        mode = "single";
        triggers = [
          {
            trigger = "event";
            event_type = "zha_event";
            event_data = { device_ieee = "84:ba:20:ff:fe:34:c0:be"; command = "stop"; };
          }
        ];
        actions = [
          {
            action = "script.turn_off";
            target.entity_id = "script.sebastian_room_dim_hold";
          }
          { variables.hold = "{{ states('input_text.sebastian_room_dim_hold') }}"; }
          {
            action = "input_text.set_value";
            target.entity_id = "input_text.sebastian_room_dim_hold";
            data.value = "";
          }
          {
            condition = "template";
            value_template = "{{ (hold | string).count('|') == 2 and is_state('light.sebastian_room', 'on') }}";
          }
          # Where the sweep was `dimReleaseLagSeconds` before the release.
          {
            action = "script.light_set";
            data = {
              lights = "light.sebastian_room";
              settings.brightness = ''
                {% set h = (hold | string).split('|') %}
                {% set elapsed = [0, as_timestamp(now()) - h[1] | float - ${toString dimReleaseLagSeconds}] | max %}
                {% set p = h[0] | float + (h[2] | int) * elapsed / ${toString sweepSeconds} %}
                {% set p = [0, [1, p] | min] | max %}
                {{ [1, (255 * p ** 2.2) | round(0) | int] | max }}
              '';
            };
          }
        ];
      }

      # Colour arrows, short press. Both arrows send absolute presets from the
      # remote's own cycle 200 → 285 → 370 → 454 → 588 mired (wrapping around),
      # together with a brightness preset: one arrow steps up the cycle, the
      # other down. The direction is read from the previous preset: one step up
      # the cycle is cooler, one step down is warmer (the remote's own presets
      # run the other way round). We ignore the presets'
      # values and take one short-press step (`pressFraction` of the range in
      # mired) in that direction. The preset is recorded even while the lights
      # are off, because the remote advances its cycle regardless.
      {
        alias = "Sebastian's room switch colour step";
        mode = "queued";
        max = 5;
        triggers = [
          {
            trigger = "event";
            event_type = "zha_event";
            event_data = { device_ieee = "84:ba:20:ff:fe:34:c0:be"; command = "move_to_color_temp"; };
          }
        ];
        actions = [
          {
            variables = {
              cycle = [ 200 285 370 454 588 ];
              preset = "{{ trigger.event.data.params.color_temp_mireds | int }}";
              previous = "{{ states('input_number.sebastian_switch_colour_preset') | float(0) | int }}";
            };
          }
          {
            # 1 = one step up the cycle: cooler, direction 1.
            # 4 = one step down: warmer, direction -1. Anything else (first
            # press, unknown preset, missed press): no step.
            # After a hold (or right after pairing) the remote restarts its
            # cycle: the warmer arrow sends 588 first, the cooler arrow 200.
            # A hold records 0 for this.
            variables.direction = ''
              {% if previous == 0 %}
                {{ 1 if preset == cycle | first else (-1 if preset == cycle | last else 0) }}
              {% elif preset in cycle and previous in cycle %}
                {% set d = (cycle.index(preset) - cycle.index(previous)) % (cycle | length) %}
                {{ 1 if d == 1 else (-1 if d == (cycle | length) - 1 else 0) }}
              {% else %}0{% endif %}
            '';
          }
          {
            action = "input_number.set_value";
            target.entity_id = "input_number.sebastian_switch_colour_preset";
            data.value = "{{ preset }}";
          }
          {
            condition = "template";
            value_template = "{{ direction != 0 and is_state('light.sebastian_room', 'on') }}";
          }
          {
            action = "script.sebastian_room_colour_step";
            data.direction = "{{ direction }}";
          }
        ];
      }

      # Colour key, hold (`enhanced_move_hue`, move_mode 1 or 3, until
      # `stop_move_step`). Mode 1 makes it cooler, mode 3 warmer. Swap the
      # signs if the directions feel backwards. A hold also restarts the
      # remote's preset cycle, so the last preset is reset to 0 (see the
      # short-press automation above), even while the lights are off.
      {
        alias = "Sebastian's room switch colour hold";
        mode = "restart";
        triggers = [
          {
            trigger = "event";
            event_type = "zha_event";
            event_data = { device_ieee = "84:ba:20:ff:fe:34:c0:be"; command = "enhanced_move_hue"; };
          }
        ];
        actions = [
          {
            action = "input_number.set_value";
            target.entity_id = "input_number.sebastian_switch_colour_preset";
            data.value = 0;
          }
          {
            condition = "state";
            entity_id = "light.sebastian_room";
            state = "on";
          }
          {
            action = "script.turn_on";
            target.entity_id = "script.sebastian_room_colour_hold";
            data.variables.direction = "{{ 1 if trigger.event.data.params.move_mode == 1 else -1 }}";
          }
        ];
      }

      # Colour key released.
      {
        alias = "Sebastian's room switch colour release";
        mode = "single";
        triggers = [
          {
            trigger = "event";
            event_type = "zha_event";
            event_data = { device_ieee = "84:ba:20:ff:fe:34:c0:be"; command = "stop_move_step"; };
          }
        ];
        actions = [
          {
            action = "script.turn_off";
            target.entity_id = "script.sebastian_room_colour_hold";
          }
        ];
      }
    ];

    "scene manual" = [
      {
        name = "Daytime";
        icon = "mdi:white-balance-sunny";
        entities = {
          "light.sebastian_room" = {
            state = "on";
            brightness = 255;
            color_temp_kelvin = 3500;
            color_mode = "color_temp";
          };
        };
      }

      {
        name = "Relax";
        icon = "mdi:sofa-single";
        entities = {
          "light.sebastian_room" = {
            state = "on";
            rgbw_color = [255 155 255 150];
            color_mode = "rgbw";
          };
        };
      }

      {
        name = "Wake-up";
        icon = "mdi:weather-sunset-up";
        entities = {
          "light.bedroom" = {
            state = "on";
            effect = "Wake-up";
          };
        };
      }
    ];
  };
}