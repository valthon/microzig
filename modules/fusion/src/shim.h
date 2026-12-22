// Pointer-only entry points into Fusion.
//
// Fusion passes and returns FusionVector, FusionQuaternion and FusionEuler (unions of float
// arrays) by value. Zig 0.17.1 lowers such unions differently from C on 32-bit Arm
// (AAPCS): it passes each FusionVector as 16 bytes aligned to an even register, so
// FusionAhrsUpdate read its gyroscope and accelerometer from the wrong registers and stack
// slots. Every such call from Zig goes through these functions instead, which take and return
// only pointers and scalars; the by-value calls happen between C functions. Fusion functions
// whose arguments are pointers and scalars only are called from Zig directly.
#ifndef FUSION_SHIM_H
#define FUSION_SHIM_H

#include "Fusion.h"

void fusion_shim_ahrs_update(FusionAhrs *ahrs, const float *gyroscope, const float *accelerometer, const float *magnetometer);
void fusion_shim_ahrs_update_no_magnetometer(FusionAhrs *ahrs, const float *gyroscope, const float *accelerometer);
void fusion_shim_ahrs_get_quaternion(const FusionAhrs *ahrs, float *quaternion);
void fusion_shim_ahrs_set_quaternion(FusionAhrs *ahrs, const float *quaternion);
void fusion_shim_ahrs_get_euler(const FusionAhrs *ahrs, float *euler);
void fusion_shim_ahrs_get_flags(const FusionAhrs *ahrs, bool *flags);
void fusion_shim_ahrs_get_gravity(const FusionAhrs *ahrs, float *vector);
void fusion_shim_ahrs_get_linear_acceleration(const FusionAhrs *ahrs, float *vector);
void fusion_shim_ahrs_get_earth_acceleration(const FusionAhrs *ahrs, float *vector);
void fusion_shim_bias_update(FusionBias *bias, const float *gyroscope, float *corrected);
void fusion_shim_bias_get_offset(const FusionBias *bias, float *offset);
void fusion_shim_bias_set_offset(FusionBias *bias, const float *offset);

#endif
