#include "shim.h"

#include <string.h>

static FusionVector vector(const float *values) {
    FusionVector result;
    memcpy(result.array, values, sizeof(result.array));
    return result;
}

void fusion_shim_ahrs_update(FusionAhrs *ahrs, const float *gyroscope, const float *accelerometer, const float *magnetometer) {
    FusionAhrsUpdate(ahrs, vector(gyroscope), vector(accelerometer), vector(magnetometer));
}

void fusion_shim_ahrs_update_no_magnetometer(FusionAhrs *ahrs, const float *gyroscope, const float *accelerometer) {
    FusionAhrsUpdateNoMagnetometer(ahrs, vector(gyroscope), vector(accelerometer));
}

void fusion_shim_ahrs_get_quaternion(const FusionAhrs *ahrs, float *quaternion) {
    const FusionQuaternion q = FusionAhrsGetQuaternion(ahrs);
    memcpy(quaternion, q.array, sizeof(q.array));
}

void fusion_shim_ahrs_set_quaternion(FusionAhrs *ahrs, const float *quaternion) {
    FusionQuaternion q;
    memcpy(q.array, quaternion, sizeof(q.array));
    FusionAhrsSetQuaternion(ahrs, q);
}

void fusion_shim_ahrs_get_euler(const FusionAhrs *ahrs, float *euler) {
    const FusionEuler e = FusionQuaternionToEuler(FusionAhrsGetQuaternion(ahrs));
    memcpy(euler, e.array, sizeof(e.array));
}

void fusion_shim_ahrs_get_flags(const FusionAhrs *ahrs, bool *flags) {
    const FusionAhrsFlags f = FusionAhrsGetFlags(ahrs);
    flags[0] = f.startup;
    flags[1] = f.overrangeRecovery;
    flags[2] = f.accelerationRecovery;
    flags[3] = f.magneticRecovery;
}

void fusion_shim_ahrs_get_gravity(const FusionAhrs *ahrs, float *vector) {
    const FusionVector v = FusionAhrsGetGravity(ahrs);
    memcpy(vector, v.array, sizeof(v.array));
}

void fusion_shim_ahrs_get_linear_acceleration(const FusionAhrs *ahrs, float *vector) {
    const FusionVector v = FusionAhrsGetLinearAcceleration(ahrs);
    memcpy(vector, v.array, sizeof(v.array));
}

void fusion_shim_ahrs_get_earth_acceleration(const FusionAhrs *ahrs, float *vector) {
    const FusionVector v = FusionAhrsGetEarthAcceleration(ahrs);
    memcpy(vector, v.array, sizeof(v.array));
}

void fusion_shim_bias_update(FusionBias *bias, const float *gyroscope, float *corrected) {
    const FusionVector v = FusionBiasUpdate(bias, vector(gyroscope));
    memcpy(corrected, v.array, sizeof(v.array));
}

void fusion_shim_bias_get_offset(const FusionBias *bias, float *offset) {
    const FusionVector v = FusionBiasGetOffset(bias);
    memcpy(offset, v.array, sizeof(v.array));
}

void fusion_shim_bias_set_offset(FusionBias *bias, const float *offset) {
    FusionBiasSetOffset(bias, vector(offset));
}
