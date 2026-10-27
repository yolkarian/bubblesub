/* FFTW 3, single precision (libfftw3f).
 *
 * <fftw3.h> cannot be translated as a whole: translate-c's C frontend (Aro)
 * sizes `long double` as 10 bytes and rejects the `long double[2]` typedef of
 * FFTW's long-double API, which this program does not use. These are the
 * declarations that header generates for `float` (its FFTW_DEFINE_API
 * expansion), restricted to what the spectrogram needs; the definitions come
 * from the real library. */
#include <stddef.h>

typedef float fftwf_complex[2];
typedef struct fftwf_plan_s *fftwf_plan;

fftwf_plan fftwf_plan_dft_r2c_1d(int n, float *in, fftwf_complex *out, unsigned flags);
void fftwf_execute(const fftwf_plan p);
void fftwf_execute_dft_r2c(const fftwf_plan p, float *in, fftwf_complex *out);
void fftwf_destroy_plan(fftwf_plan p);

void *fftwf_malloc(size_t n);
float *fftwf_alloc_real(size_t n);
fftwf_complex *fftwf_alloc_complex(size_t n);
void fftwf_free(void *p);

/* Planner flags (fftw3.h). */
#define FFTW_MEASURE (0U)
#define FFTW_DESTROY_INPUT (1U << 0)
#define FFTW_UNALIGNED (1U << 1)
#define FFTW_PRESERVE_INPUT (1U << 4)
#define FFTW_ESTIMATE (1U << 6)
