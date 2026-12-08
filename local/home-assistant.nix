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
  imports = [ home-assistant/samus-nightlight-off.nix ];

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
      # Sunrise for Samu's lights: fades from off through deep orange (1000 K)
      # to full brightness at 5000 K. Each step is sent at the start of its
      # interval and fades for the whole interval, so the first step fades up
      # from off and the last fade ends exactly `duration` seconds after start.
      # Brightness follows a power curve (dim for longer, as the eye perceives
      # it); colour temperature rises by an even ratio per step, so it doesn't
      # linger in deep red or rush through the warm tones. Stops when someone
      # switches the lights off or changes their brightness.
      samu_sunrise = {
        alias = "Samu's sunrise";
        icon = "mdi:weather-sunset-up";
        mode = "single";
        variables = {
          target = "light.samu_s_lights";
          duration = 1800;
          steps = 30;
          start_kelvin = 1000;
          end_kelvin = 5000;
          end_brightness = 255;
          gamma = 2.2;
        };
        sequence = [
          {
            # Separate step: Nix sorts attribute names, and these need the
            # variables above to exist already.
            variables = {
              step_seconds = "{{ duration / steps }}";
              start_ts = "{{ as_timestamp(now()) }}";
            };
          }
          {
            repeat = {
              count = "{{ steps }}";
              sequence = [
                {
                  variables = {
                    i = "{{ repeat.index }}";
                    step_brightness = "{{ [1, (end_brightness * (repeat.index / steps) ** gamma) | round(0) | int] | max }}";
                    prev_brightness = "{{ [1, (end_brightness * ((repeat.index - 1) / steps) ** gamma) | round(0) | int] | max }}";
                    step_kelvin = "{{ (start_kelvin * (end_kelvin / start_kelvin) ** (repeat.index / steps)) | round(0) | int }}";
                  };
                }
                {
                  "if" = [
                    {
                      condition = "template";
                      value_template = ''
                        {% set b = state_attr(target, 'brightness') %}
                        {{ i > 1 and (is_state(target, 'off') or b is none or (b | int - prev_brightness) | abs > 5) }}
                      '';
                    }
                  ];
                  "then" = [
                    { stop = "Lights were changed by hand during the sunrise."; }
                  ];
                }
                {
                  action = "light.turn_on";
                  target.entity_id = "{{ target }}";
                  data = {
                    brightness = "{{ step_brightness }}";
                    color_temp_kelvin = "{{ step_kelvin }}";
                    transition = "{{ step_seconds }}";
                  };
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
            action = "light.turn_on";
            target.entity_id = "light.sebastian_room";
            data = {
              brightness = "{{ new_brightness }}";
              transition = "{{ transition | default(0.3) }}";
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
            action = "light.turn_on";
            target.entity_id = "light.sebastian_room";
            data = {
              color_temp_kelvin = "{{ new_kelvin }}";
              transition = "{{ transition | default(0.3) }}";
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
                  action = "light.turn_on";
                  target.entity_id = "light.sebastian_room";
                  data = {
                    brightness = "{{ [1, (255 * p ** 2.2) | round(0) | int] | max }}";
                    transition = dimRepeatSeconds;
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
      ###############
      ### Bedroom ###
      ###############
      {
        alias = "Bedroom morning on";
        mode = "single";
        triggers = [
          {
            trigger = "time";
            at = "06:30:00";
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = "light.bedroom";
            state = "off";
            for = { hours = 0; minutes = 1; seconds = 0; };
          }
        ];
        actions = [
          {
            action = "scene.turn_on";
            target.entity_id = "scene.wake_up";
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
            action = "light.turn_off";
            target.entity_id = "light.samu_s_lights";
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
            action = "light.turn_on";
            target.entity_id = "light.samu_s_lights";
            data = {
              brightness = 255;
              transition = 2;
              color_temp_kelvin = 2700;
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
            action = "light.turn_on";
            target.entity_id = "light.sebastian_room";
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
            action = "light.turn_off";
            target.entity_id = "light.sebastian_room";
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
                    action = "light.turn_on";
                    target.entity_id = "light.sebastian_room";
                    data.brightness = 1;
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
                    action = "light.turn_on";
                    target.entity_id = "light.sebastian_room";
                    data.brightness = 1;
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
            action = "light.turn_on";
            target.entity_id = "light.sebastian_room";
            data.brightness = ''
              {% set h = (hold | string).split('|') %}
              {% set elapsed = [0, as_timestamp(now()) - h[1] | float - ${toString dimReleaseLagSeconds}] | max %}
              {% set p = h[0] | float + (h[2] | int) * elapsed / ${toString sweepSeconds} %}
              {% set p = [0, [1, p] | min] | max %}
              {{ [1, (255 * p ** 2.2) | round(0) | int] | max }}
            '';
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