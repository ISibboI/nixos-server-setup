{ config, pkgs, ... }: {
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