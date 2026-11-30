{
  lib,
  newScope,
  beamPackages,
  buildGleam,
  fetchgit,
}:

let
  inherit (beamPackages) buildMix buildRebar3 fetchHex;
in

lib.makeScope newScope (self: {
  argv = buildGleam {
    name = "argv";
    version = "1.1.0";
    otpApplication = "argv";

    src = fetchHex {
      pkg = "argv";
      version = "1.1.0";
      sha256 = "sha256-MnfRAESL20opttWMDzb2McvDSei90JdmxjCd8gKDEUA=";
    };
  };

  directories = buildGleam {
    name = "directories";
    version = "1.2.0";
    otpApplication = "directories";

    src = fetchHex {
      pkg = "directories";
      version = "1.2.0";
      sha256 = "sha256-0TCQz832dZuHIX6N3XOnWQOnABSKgsHTN5nzM+JJv54=";
    };

    beamDeps = with self; [
      envoy
      gleam_stdlib
      platform
      simplifile
    ];
  };

  envoy = buildGleam {
    name = "envoy";
    version = "1.2.0";
    otpApplication = "envoy";

    src = fetchHex {
      pkg = "envoy";
      version = "1.2.0";
      sha256 = "sha256-nG+7a/oCpSeYvuxZd6c4ytbkoFf0tn/QyAYa0lAsGRo=";
    };

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  filepath = buildGleam {
    name = "filepath";
    version = "1.1.2";
    otpApplication = "filepath";

    src = fetchHex {
      pkg = "filepath";
      version = "1.1.2";
      sha256 = "sha256-sGqa8L8Q5RQB1kuY5LYn8dLkjBVJZ9p69NCRR4Cm1Ao=";
    };

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  glance = buildGleam {
    name = "glance";
    version = "7.0.0";
    otpApplication = "glance";

    src = fetchHex {
      pkg = "glance";
      version = "7.0.0";
      sha256 = "sha256-6lKYaWVAjUMAOhdg5BRXST65YJjeGT5q2GRpMOwZDLk=";
    };

    beamDeps = with self; [
      gleam_stdlib
      glexer
    ];
  };

  glanty = buildGleam {
    name = "glanty";
    version = "1.0.0";
    otpApplication = "glanty";

    src = ../glanty;

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  glanty_connectors = buildGleam {
    name = "glanty_connectors";
    version = "1.0.0";
    otpApplication = "glanty_connectors";

    src = ../glanty_connectors;

    beamDeps = with self; [
      glanty_llm
      gleam_json
      gleam_stdlib
    ];
  };

  glanty_llm = buildGleam {
    name = "glanty_llm";
    version = "1.0.0";
    otpApplication = "glanty_llm";

    src = ../glanty_llm;

    beamDeps = with self; [
      argv
      envoy
      glanty
      glanty_value
      gleam_javascript
      gleam_json
      gleam_stdlib
    ];
  };

  glanty_mcp = buildGleam {
    name = "glanty_mcp";
    version = "1.0.0";
    otpApplication = "glanty_mcp";

    src = ../glanty_mcp;

    beamDeps = with self; [
      glanty
      glanty_value
      gleam_json
      gleam_stdlib
    ];
  };

  glanty_otp = buildGleam {
    name = "glanty_otp";
    version = "1.0.0";
    otpApplication = "glanty_otp";

    src = ../glanty_otp;

    beamDeps = with self; [
      glanty
      gleam_erlang
      gleam_stdlib
    ];
  };

  glanty_value = buildGleam {
    name = "glanty_value";
    version = "1.0.0";
    otpApplication = "glanty_value";

    src = ../glanty_value;

    beamDeps = with self; [
      gleam_json
      gleam_stdlib
    ];
  };

  gleam_crypto = buildGleam {
    name = "gleam_crypto";
    version = "1.6.0";
    otpApplication = "gleam_crypto";

    src = fetchHex {
      pkg = "gleam_crypto";
      version = "1.6.0";
      sha256 = "sha256-Lenk71PPb+4EnU92VzH3F496Ea764A7uY791NrNUrT8=";
    };

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  gleam_erlang = buildGleam {
    name = "gleam_erlang";
    version = "1.3.0";
    otpApplication = "gleam_erlang";

    src = fetchHex {
      pkg = "gleam_erlang";
      version = "1.3.0";
      sha256 = "sha256-ESStOqIRQ+WvD8XPPZUp9tuMoD5DpVcRtgtrezh0N1w=";
    };

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  gleam_javascript = buildGleam {
    name = "gleam_javascript";
    version = "1.0.1";
    otpApplication = "gleam_javascript";

    src = fetchHex {
      pkg = "gleam_javascript";
      version = "1.0.1";
      sha256 = "sha256-1ULEtPQOlC9dM3LVJEGfpSGnu5LWIa9pbMKG6J2ILVU=";
    };

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  gleam_json = buildGleam {
    name = "gleam_json";
    version = "3.1.0";
    otpApplication = "gleam_json";

    src = fetchHex {
      pkg = "gleam_json";
      version = "3.1.0";
      sha256 = "sha256-RP2qiEe+j8SMp6HAiXBr1UutzExFsjepku3fnyzbKDY=";
    };

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  gleam_otp = buildGleam {
    name = "gleam_otp";
    version = "1.3.0";
    otpApplication = "gleam_otp";

    src = fetchHex {
      pkg = "gleam_otp";
      version = "1.3.0";
      sha256 = "sha256-3kymhQhC8CZu6VMXol3WoKDyDN+rfArcLmMlHXw8cuw=";
    };

    beamDeps = with self; [
      gleam_erlang
      gleam_stdlib
    ];
  };

  gleam_stdlib = buildGleam {
    name = "gleam_stdlib";
    version = "1.0.5";
    otpApplication = "gleam_stdlib";

    src = fetchHex {
      pkg = "gleam_stdlib";
      version = "1.0.5";
      sha256 = "sha256-zuW2wHaoW0X2DFhfQxbGPsi3EnwRnVc4w5WKnE1QQE4=";
    };
  };

  gleam_time = buildGleam {
    name = "gleam_time";
    version = "1.11.0";
    otpApplication = "gleam_time";

    src = fetchHex {
      pkg = "gleam_time";
      version = "1.11.0";
      sha256 = "sha256-OreJw+1Oud2nKD9Gw8+DpUh8nPt5DcP/j4rLW/e3psE=";
    };

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  gleeunit = buildGleam {
    name = "gleeunit";
    version = "1.11.0";
    otpApplication = "gleeunit";

    src = fetchHex {
      pkg = "gleeunit";
      version = "1.11.0";
      sha256 = "sha256-7DGrp0JWrqUx7fgWmTHXdbuzhP7QqKG9xN2TVOPiGCY=";
    };

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  glexer = buildGleam {
    name = "glexer";
    version = "2.5.0";
    otpApplication = "glexer";

    src = fetchHex {
      pkg = "glexer";
      version = "2.5.0";
      sha256 = "sha256-1CPPY7jU+WVO9T0K9JBLJJ6wZ5vUHGNEAXCsUIycxl4=";
    };

    beamDeps = with self; [
      gleam_stdlib
      splitter
    ];
  };

  glinter = buildGleam {
    name = "glinter";
    version = "2.19.2";
    otpApplication = "glinter";

    src = fetchHex {
      pkg = "glinter";
      version = "2.19.2";
      sha256 = "sha256-Gcu0145Y5U1rDoVUw4ncAQcTNPsR6RQMlIfJpLvKYVg=";
    };

    beamDeps = with self; [
      argv
      glance
      gleam_json
      gleam_stdlib
      simplifile
      tom
    ];
  };

  platform = buildGleam {
    name = "platform";
    version = "1.0.0";
    otpApplication = "platform";

    src = fetchHex {
      pkg = "platform";
      version = "1.0.0";
      sha256 = "sha256-gzlCCpWtiarA+C9MPbjdQBBBdC1sP0YTKoc59q63U5E=";
    };
  };

  simplifile = buildGleam {
    name = "simplifile";
    version = "2.7.0";
    otpApplication = "simplifile";

    src = fetchHex {
      pkg = "simplifile";
      version = "2.7.0";
      sha256 = "sha256-onJ2J7Bj6HNRk0x/fwCPLR/bFvbeC4x5+eRkWc/JwWQ=";
    };

    beamDeps = with self; [
      filepath
      gleam_stdlib
    ];
  };

  splitter = buildGleam {
    name = "splitter";
    version = "1.3.0";
    otpApplication = "splitter";

    src = fetchHex {
      pkg = "splitter";
      version = "1.3.0";
      sha256 = "sha256-jxSFMG4NWRaKOeEu2IRPn2FuxZw8Y6/P2uBNvWhpDLw=";
    };

    beamDeps = with self; [
      gleam_stdlib
    ];
  };

  storail = buildGleam {
    name = "storail";
    version = "3.2.0";
    otpApplication = "storail";

    src = fetchHex {
      pkg = "storail";
      version = "3.2.0";
      sha256 = "sha256-DIrO7gEllRTD1PZugRufb5WSx6brwHOljkpv6Xp65QU=";
    };

    beamDeps = with self; [
      directories
      filepath
      gleam_crypto
      gleam_json
      gleam_stdlib
      simplifile
    ];
  };

  tom = buildGleam {
    name = "tom";
    version = "2.1.0";
    otpApplication = "tom";

    src = fetchHex {
      pkg = "tom";
      version = "2.1.0";
      sha256 = "sha256-3PBMt6s11Yz8WYxm6i4YFtFgdZgCyJsrpiOHgNWbwlY=";
    };

    beamDeps = with self; [
      gleam_stdlib
      gleam_time
    ];
  };
})
