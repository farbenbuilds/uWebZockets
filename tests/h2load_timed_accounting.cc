// Built in place of the benchmark tool entry point in an nghttp2 build tree.
#define main h2load_production_main
#include "h2load_under_test.cc"
#undef main

namespace {
using h2load::Phase;

struct Case {
  const char *name;
  Phase header_phase;
  Phase close_phase;
  std::string_view status;
  bool reset;
  bool timeout;
  size_t started;
  size_t done;
  size_t completed;
  size_t succeeded;
  size_t failed;
  size_t errored;
  size_t timedout;
  size_t status_2xx;
  size_t status_5xx;
};

bool check(const Case &test) {
  auto &config = h2load::config;
  config.duration = 10;
  config.warm_up_time = 2;
  using nghttp2::http2::make_field_nv;
  config.nva = {{make_field_nv(":method", "GET"), make_field_nv(":scheme", "http"),
                 make_field_nv(":path", "/"), make_field_nv(":authority", "localhost")}};
  h2load::Worker worker(0, nullptr, 0, 1, 0, 8, &config);
  h2load::Client client(0, &worker, 0);
  client.session = std::make_unique<h2load::Http2Session>(&client);
  client.session->on_connect();
  worker.current_phase = test.header_phase;
  constexpr int stream_id = 1;
  if (!client.submit_request()) {
    return false;
  }
  client.record_request_time(client.get_req_stat(stream_id));
  const std::string_view status_header = ":status";
  client.on_header(stream_id, nghttp2::as_uint8_span(std::span(status_header)),
                   nghttp2::as_uint8_span(std::span(test.status)));
  worker.current_phase = test.close_phase;
  if (test.timeout) {
    client.process_timedout_streams();
  } else {
    client.on_stream_close(stream_id, !test.reset, true);
  }

  const auto &stats = worker.stats;
  bool valid = true;
  const auto expect = [&](const char *field, size_t actual, size_t expected) {
    if (actual != expected) {
      std::println(stderr, "{}: {}: got {}, expected {}", test.name, field,
                   actual, expected);
      valid = false;
    }
  };
  expect("started", stats.req_started, test.started);
  expect("done", stats.req_done, test.done);
  expect("rate numerator", stats.req_success, test.completed);
  expect("latency samples", stats.req_stats.size(), test.completed);
  expect("succeeded", stats.req_status_success, test.succeeded);
  expect("failed", stats.req_failed, test.failed);
  expect("errored", stats.req_error, test.errored);
  expect("timeout", stats.req_timedout, test.timedout);
  expect("2xx", stats.status[2], test.status_2xx);
  expect("5xx", stats.status[5], test.status_5xx);
  return valid;
}
} // namespace

int main() {
  constexpr auto warmup = Phase::WARM_UP;
  constexpr auto measure = Phase::MAIN_DURATION;
  constexpr auto cutoff = Phase::DURATION_OVER;
  const Case cases[] = {
    {"warmup crossing", warmup, measure, "200", false, false, 1, 1, 1, 1, 0, 0, 0, 1, 0},
    {"cutoff crossing", measure, cutoff, "200", false, false, 0, 0, 0, 0, 0, 0, 0, 0, 0},
    {"measured 200", measure, measure, "200", false, false, 1, 1, 1, 1, 0, 0, 0, 1, 0},
    {"warmup 503", warmup, measure, "503", false, false, 1, 1, 1, 0, 1, 0, 0, 0, 1},
    {"measured reset", measure, measure, "200", true, false, 1, 1, 0, 0, 1, 1, 0, 0, 0},
    {"measured timeout", measure, measure, "200", false, true, 0, 0, 0, 0, 2, 2, 1, 0, 0},
  };
  bool valid = true;
  for (const auto &test : cases) {
    if (!check(test)) {
      valid = false;
    }
  }
  return valid ? EXIT_SUCCESS : EXIT_FAILURE;
}
